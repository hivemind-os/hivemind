-------------------------- MODULE TriggerDeduplication --------------------------
(***************************************************************************
 * Formal TLA+ specification of HiveMind OS workflow trigger deduplication,
 * startup EventLog replay, live EventBus subscription, and cron catch-up
 * across daemon crashes and restarts.
 *
 * Rust source modeled:
 *   crates\hive-workflow-service\src\triggers.rs
 *     - TriggerManager::start()
 *     - replay_missed_events()
 *     - evaluate_event() (pre-launch mark_trigger_seen + auto_launch)
 *     - tick_cron() (auto_launch + set_cron_last_run)
 *
 * Parameterized by Mode:
 *   - "current"  : models the current Rust implementation:
 *                  (a) replay_missed_events() runs BEFORE subscribing to
 *                      the live EventBus, creating a gap where arriving
 *                      events are missed when the cursor advances;
 *                  (b) mark_trigger_seen() persists in a separate DB write
 *                      BEFORE workflow instance creation, so a crash in
 *                      between permanently suppresses the trigger;
 *                  (c) tick_cron() launches workflows BEFORE persisting
 *                      set_cron_last_run(), so a crash in between causes
 *                      duplicate cron launches on restart.
 *   - "hardened" : models the fixed protocol:
 *                  (a) subscribe to EventBus BEFORE replaying EventLog;
 *                  (b) atomic SQLite transaction pairing dedup/cron-cursor
 *                      recording with workflow instance creation.
 ***************************************************************************)

EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
    Mode,           \* "current" or "hardened"
    MaxEvents,      \* Number of external events to model (e.g. 2)
    MaxCronTicks,   \* Number of due cron occurrences (e.g. 1)
    MaxCrashes      \* Bound on daemon crashes (e.g. 1)

ASSUME Mode \in {"current", "hardened"}
ASSUME MaxEvents \in Nat /\ MaxEvents >= 1
ASSUME MaxCronTicks \in Nat /\ MaxCronTicks >= 1
ASSUME MaxCrashes \in Nat

EventIds == 1..MaxEvents
CronIds  == 1..MaxCronTicks

VARIABLES
    \* Durable external/DB state (survives crashes)
    eventLog,           \* Subset of EventIds persisted to EventLog (ID = timestamp)
    nextEventId,        \* Next event ID to arrive (1..MaxEvents+1)
    replayCursor,       \* Persisted event_replay_cursor (0 = unset)
    dedupTable,         \* Subset of EventIds recorded in trigger_dedup_v2
    eventLaunched,      \* [EventIds -> 0..2] persisted workflow instances per event
    cronLastRun,        \* Persisted cron_state_v2 last_run_ms (0..MaxCronTicks)
    cronLaunched,       \* [CronIds -> 0..2] persisted workflow instances per cron tick

    \* Volatile daemon runtime state (reset on crash)
    daemonState,        \* "Booting", "Replaying", "Running", "Crashed"
    subscribed,         \* Whether TriggerManager has subscribed to live EventBus
    busQueue,           \* Subset of EventIds queued for the live EventBus subscriber
    replayPending,      \* Subset of EventIds loaded by replay_missed_events
    inFlightKind,       \* "None", "EventDedupRecorded", "CronLaunched"
    inFlightId,         \* 0 or active EventId/CronId
    crashes             \* Number of crashes occurred so far

vars == <<eventLog, nextEventId, replayCursor, dedupTable, eventLaunched,
          cronLastRun, cronLaunched, daemonState, subscribed, busQueue,
          replayPending, inFlightKind, inFlightId, crashes>>

-----------------------------------------------------------------------------
\* Initial state: daemon booting with an empty EventLog and 1 due cron tick.
-----------------------------------------------------------------------------

Init ==
    /\ eventLog = {}
    /\ nextEventId = 1
    /\ replayCursor = 0
    /\ dedupTable = {}
    /\ eventLaunched = [e \in EventIds |-> 0]
    /\ cronLastRun = 0
    /\ cronLaunched = [c \in CronIds |-> 0]
    /\ daemonState = "Booting"
    /\ subscribed = FALSE
    /\ busQueue = {}
    /\ replayPending = {}
    /\ inFlightKind = "None"
    /\ inFlightId = 0
    /\ crashes = 0

-----------------------------------------------------------------------------
\* Environment: a new durable event is written to EventLog and published on
\* EventBus (delivered to busQueue only if TriggerManager is subscribed).
-----------------------------------------------------------------------------

PublishEvent ==
    /\ nextEventId <= MaxEvents
    /\ eventLog' = eventLog \cup {nextEventId}
    /\ busQueue' = IF subscribed THEN busQueue \cup {nextEventId} ELSE busQueue
    /\ nextEventId' = nextEventId + 1
    /\ UNCHANGED <<replayCursor, dedupTable, eventLaunched, cronLastRun,
                   cronLaunched, daemonState, subscribed, replayPending,
                   inFlightKind, inFlightId, crashes>>

-----------------------------------------------------------------------------
\* Startup sequence (triggers.rs:start + replay_missed_events)
-----------------------------------------------------------------------------

\* Step 1 of boot:
\*   - "hardened": subscribe to EventBus FIRST, then snapshot EventLog >= cursor.
\*   - "current" : snapshot EventLog >= cursor BEFORE subscribing to EventBus.
BootBeginReplay ==
    /\ daemonState = "Booting"
    /\ IF Mode = "hardened" THEN
           subscribed' = TRUE
       ELSE
           subscribed' = FALSE
    /\ replayPending' = {e \in eventLog : e >= replayCursor}
    /\ daemonState' = "Replaying"
    /\ UNCHANGED <<eventLog, nextEventId, replayCursor, dedupTable,
                   eventLaunched, cronLastRun, cronLaunched, busQueue,
                   inFlightKind, inFlightId, crashes>>

\* Finish replay: advance cursor and enter Running (subscribing now if "current").
\* Notice in "current" mode, if an event arrived AFTER BootBeginReplay snapshotted
\* eventLog and BEFORE BootFinishReplay subscribes:
\*   - if cursor was 0 and replayPending was empty, replay_missed_events sets
\*     cursor := nextEventId (startup_now), skipping the newly arrived event!
\*   - even if cursor stayed lower, the event won't be seen until a future restart.
BootFinishReplay ==
    /\ daemonState = "Replaying"
    /\ replayPending = {}
    /\ inFlightKind = "None"
    /\ daemonState' = "Running"
    /\ subscribed' = TRUE
    /\ replayCursor' =
        IF Mode = "current" THEN
            IF replayCursor = 0 /\ eventLog = {} THEN nextEventId
            ELSE IF eventLog # {} THEN
                LET maxE == CHOOSE m \in eventLog : \A x \in eventLog : m >= x
                IN IF maxE + 1 > replayCursor THEN maxE + 1 ELSE replayCursor
            ELSE replayCursor
        ELSE
            \* Hardened: only advance cursor past events actually recorded in dedupTable
            IF dedupTable = {} THEN replayCursor
            ELSE
                LET maxD == CHOOSE m \in dedupTable : \A x \in dedupTable : m >= x
                IN IF maxD + 1 > replayCursor THEN maxD + 1 ELSE replayCursor
    /\ UNCHANGED <<eventLog, nextEventId, dedupTable, eventLaunched,
                   cronLastRun, cronLaunched, busQueue, replayPending,
                   inFlightKind, inFlightId, crashes>>

-----------------------------------------------------------------------------
\* Event processing: evaluate_event() + auto_launch()
-----------------------------------------------------------------------------

\* Pick an event from replayPending (during Replaying) or busQueue (during Running).
\* In "current" mode, recording dedup and creating the workflow instance are
\* TWO separate steps (crash window in between!).
CurrentRecordDedup(e) ==
    /\ Mode = "current"
    /\ inFlightKind = "None"
    /\ \/ (daemonState = "Replaying" /\ e \in replayPending)
       \/ (daemonState = "Running"   /\ e \in busQueue)
    /\ IF e \in dedupTable THEN
           \* Already seen — drop from queue without launching.
           /\ replayPending' = replayPending \ {e}
           /\ busQueue'      = busQueue \ {e}
           /\ UNCHANGED <<dedupTable, inFlightKind, inFlightId>>
       ELSE
           \* Persist dedup FIRST (triggers.rs:621), instance not created yet!
           /\ dedupTable'    = dedupTable \cup {e}
           /\ inFlightKind'  = "EventDedupRecorded"
           /\ inFlightId'    = e
           /\ UNCHANGED <<replayPending, busQueue>>
    /\ UNCHANGED <<eventLog, nextEventId, replayCursor, eventLaunched,
                   cronLastRun, cronLaunched, daemonState, subscribed, crashes>>

CurrentCompleteEventLaunch ==
    /\ Mode = "current"
    /\ inFlightKind = "EventDedupRecorded"
    /\ LET e == inFlightId IN
       /\ eventLaunched' = [eventLaunched EXCEPT ![e] = IF @ < 2 THEN @ + 1 ELSE 2]
       /\ replayPending' = replayPending \ {e}
       /\ busQueue'      = busQueue \ {e}
       /\ inFlightKind'  = "None"
       /\ inFlightId'    = 0
    /\ UNCHANGED <<eventLog, nextEventId, replayCursor, dedupTable,
                   cronLastRun, cronLaunched, daemonState, subscribed, crashes>>

\* In "hardened" mode, dedup check + dedup insert + workflow instance creation
\* execute inside a SINGLE atomic SQLite transaction.
HardenedProcessEvent(e) ==
    /\ Mode = "hardened"
    /\ inFlightKind = "None"
    /\ \/ (daemonState = "Replaying" /\ e \in replayPending)
       \/ (daemonState = "Running"   /\ e \in busQueue)
    /\ IF e \in dedupTable THEN
           /\ UNCHANGED <<dedupTable, eventLaunched>>
       ELSE
           /\ dedupTable'    = dedupTable \cup {e}
           /\ eventLaunched' = [eventLaunched EXCEPT ![e] = IF @ < 2 THEN @ + 1 ELSE 2]
    /\ replayPending' = replayPending \ {e}
    /\ busQueue'      = busQueue \ {e}
    /\ UNCHANGED <<eventLog, nextEventId, replayCursor, cronLastRun,
                   cronLaunched, daemonState, subscribed, inFlightKind,
                   inFlightId, crashes>>

-----------------------------------------------------------------------------
\* Cron processing: tick_cron() (triggers.rs:664-780)
-----------------------------------------------------------------------------

\* In "current" mode, auto_launch() persists the workflow instance FIRST,
\* and set_cron_last_run() runs in a LATER step (crash window -> double launch!).
CurrentCronLaunch ==
    /\ Mode = "current"
    /\ daemonState = "Running"
    /\ inFlightKind = "None"
    /\ cronLastRun < MaxCronTicks
    /\ LET c == cronLastRun + 1 IN
       /\ cronLaunched' = [cronLaunched EXCEPT ![c] = IF @ < 2 THEN @ + 1 ELSE 2]
       /\ inFlightKind' = "CronLaunched"
       /\ inFlightId'   = c
    /\ UNCHANGED <<eventLog, nextEventId, replayCursor, dedupTable,
                   eventLaunched, cronLastRun, daemonState, subscribed,
                   busQueue, replayPending, crashes>>

CurrentCronPersistCursor ==
    /\ Mode = "current"
    /\ daemonState = "Running"
    /\ inFlightKind = "CronLaunched"
    /\ cronLastRun'  = inFlightId
    /\ inFlightKind' = "None"
    /\ inFlightId'   = 0
    /\ UNCHANGED <<eventLog, nextEventId, replayCursor, dedupTable,
                   eventLaunched, cronLaunched, daemonState, subscribed,
                   busQueue, replayPending, crashes>>

\* In "hardened" mode, cron instance creation and cron_state_v2 cursor update
\* commit atomically in the same SQLite transaction.
HardenedCronLaunch ==
    /\ Mode = "hardened"
    /\ daemonState = "Running"
    /\ inFlightKind = "None"
    /\ cronLastRun < MaxCronTicks
    /\ LET c == cronLastRun + 1 IN
       /\ cronLaunched' = [cronLaunched EXCEPT ![c] = IF @ < 2 THEN @ + 1 ELSE 2]
       /\ cronLastRun'  = c
    /\ UNCHANGED <<eventLog, nextEventId, replayCursor, dedupTable,
                   eventLaunched, daemonState, subscribed, busQueue,
                   replayPending, inFlightKind, inFlightId, crashes>>

-----------------------------------------------------------------------------
\* Crash and restart
-----------------------------------------------------------------------------

DaemonCrash ==
    /\ crashes < MaxCrashes
    /\ daemonState \in {"Replaying", "Running"}
    /\ daemonState'   = "Crashed"
    /\ subscribed'    = FALSE
    /\ busQueue'      = {}
    /\ replayPending' = {}
    /\ inFlightKind'  = "None"
    /\ inFlightId'    = 0
    /\ crashes'       = crashes + 1
    /\ UNCHANGED <<eventLog, nextEventId, replayCursor, dedupTable,
                   eventLaunched, cronLastRun, cronLaunched>>

DaemonRestart ==
    /\ daemonState = "Crashed"
    /\ daemonState' = "Booting"
    /\ UNCHANGED <<eventLog, nextEventId, replayCursor, dedupTable,
                   eventLaunched, cronLastRun, cronLaunched, subscribed,
                   busQueue, replayPending, inFlightKind, inFlightId, crashes>>

-----------------------------------------------------------------------------
\* Specification with weak fairness on recovery & processing (not crashes)
-----------------------------------------------------------------------------

Next ==
    \/ PublishEvent
    \/ BootBeginReplay
    \/ BootFinishReplay
    \/ \E e \in EventIds : CurrentRecordDedup(e)
    \/ CurrentCompleteEventLaunch
    \/ \E e \in EventIds : HardenedProcessEvent(e)
    \/ CurrentCronLaunch
    \/ CurrentCronPersistCursor
    \/ HardenedCronLaunch
    \/ DaemonCrash
    \/ DaemonRestart

Fairness ==
    /\ WF_vars(DaemonRestart)
    /\ WF_vars(BootBeginReplay)
    /\ WF_vars(BootFinishReplay)
    /\ \A e \in EventIds : WF_vars(CurrentRecordDedup(e))
    /\ WF_vars(CurrentCompleteEventLaunch)
    /\ \A e \in EventIds : WF_vars(HardenedProcessEvent(e))
    /\ WF_vars(CurrentCronLaunch)
    /\ WF_vars(CurrentCronPersistCursor)
    /\ WF_vars(HardenedCronLaunch)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Invariants & Liveness Properties
-----------------------------------------------------------------------------

TypeOK ==
    /\ eventLog \subseteq EventIds
    /\ nextEventId \in 1..(MaxEvents + 1)
    /\ replayCursor \in 0..(MaxEvents + 1)
    /\ dedupTable \subseteq EventIds
    /\ eventLaunched \in [EventIds -> 0..2]
    /\ cronLastRun \in 0..MaxCronTicks
    /\ cronLaunched \in [CronIds -> 0..2]
    /\ daemonState \in {"Booting", "Replaying", "Running", "Crashed"}
    /\ subscribed \in BOOLEAN
    /\ busQueue \subseteq EventIds
    /\ replayPending \subseteq EventIds
    /\ inFlightKind \in {"None", "EventDedupRecorded", "CronLaunched"}
    /\ crashes \in 0..MaxCrashes

\* INV-1: Every event and every cron occurrence launches at most one workflow.
AtMostOnceLaunch ==
    /\ \A e \in EventIds : eventLaunched[e] <= 1
    /\ \A c \in CronIds  : cronLaunched[c]  <= 1

\* INV-2: No event is permanently suppressed in dedupTable without a matching
\* persisted workflow instance (unless currently mid-step before crash).
NoOrphanDedupEntry ==
    \A e \in dedupTable :
        (inFlightKind = "EventDedupRecorded" /\ inFlightId = e)
        \/ eventLaunched[e] >= 1

\* LIVENESS-1: Every published durable event is eventually launched exactly once.
AllEventsEventuallyLaunched ==
    \A e \in EventIds : (e \in eventLog) ~> (eventLaunched[e] = 1)

\* LIVENESS-2: Every due cron occurrence is eventually launched.
AllCronsEventuallyLaunched ==
    \A c \in CronIds : <>(cronLaunched[c] = 1)

=============================================================================
