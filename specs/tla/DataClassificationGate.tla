------------------------ MODULE DataClassificationGate ------------------------
(***************************************************************************
 * Formal TLA+ specification of HiveMind OS data-classification enforcement,
 * session taint escalation, parallel tool execution, and child-agent
 * delegation.
 *
 * Rust source modeled:
 *   crates\hive-classification\src\gate.rs
 *   crates\hive-loop\src\classification_middleware.rs
 *   crates\hive-loop\src\legacy\tool_execution.rs
 *   crates\hive-loop\src\legacy\tool_handlers.rs
 *   crates\hive-agents\src\runner.rs
 *
 * Sensitivity lattice (hive_classification::DataClass / ChannelClass):
 *   0 = Public, 1 = Internal, 2 = Confidential, 3 = Restricted
 *
 * Parameterized by Mode:
 *   - "current"  : models the current Rust implementation:
 *                  (a) handle_get_agent_result_tool / handle_wait_for_agent_tool
 *                      return hardcoded `DataClass::Internal` and
 *                      DataClassificationMiddleware::after_tool_result only
 *                      inspects FILE_READ_TOOLS — so Restricted data read by
 *                      a child agent enters the parent's context without
 *                      escalating parent `effective_data_class`;
 *                  (b) in ToolExecutionMode::Parallel, an outbound tool
 *                      snapshots `effective_dc` before waiting on
 *                      UserInteractionGate and does NOT re-verify
 *                      `effective_data_class` before executing side effects
 *                      after approval (only post-redacting the return value).
 *   - "hardened" : models the fixed protocol:
 *                  (a) child agents report their high-water `effective_data_class`
 *                      back to the parent, and after_tool_result escalates
 *                      `effective_data_class` for ALL tool results;
 *                  (b) outbound side-effecting tools re-verify current
 *                      `effective_data_class` immediately before execution
 *                      (failing/re-prompting if escalated during approval wait).
 ***************************************************************************)

EXTENDS Integers

CONSTANTS
    Mode    \* "current" or "hardened"

ASSUME Mode \in {"current", "hardened"}

Public       == 0
Internal     == 1
Confidential == 2
Restricted   == 3
Classes      == 0..3

Max(a, b) == IF a >= b THEN a ELSE b

VARIABLES
    \* Parent session state
    parentEffectiveDC,      \* AtomicU8 high-water mark tracked by LoopContext
    parentTaint,            \* Ground-truth max sensitivity of data in parent context

    \* Child agent state (spawned via core.spawn_agent)
    childState,             \* "None", "Running", "Completed", "ResultCollected"
    childEffectiveDC,       \* Child's own AtomicU8 effective_data_class
    childTaint,             \* Ground-truth max sensitivity of data in child context

    \* Parallel file-read tool in parent's batch
    fileReadState,          \* "Idle", "Done"
    fileClass,              \* Classification of workspace file being read (0..3)

    \* Outbound tool in parent's batch (e.g. http.request / comm.send_external_message)
    sendState,              \* "Idle", "WaitingApproval", "Approved", "Executed", "Denied"
    sendChannelMax,         \* ChannelClass max_allowed (Public=0 or Internal=1)
    sendCheckedDC,          \* Snapshot of parentEffectiveDC taken at entry
    sendApprovedForDC,      \* Max DataClass the user explicitly approved override for (-1 = none)
    sendNeedsAskRule,       \* Whether session/connector policy requires approval even without violation

    \* Safety audit latch: TRUE if outbound side effect ran while tainted above
    \* channel max without an approval covering the true taint level.
    exfiltrated

vars == <<parentEffectiveDC, parentTaint, childState, childEffectiveDC,
          childTaint, fileReadState, fileClass, sendState, sendChannelMax,
          sendCheckedDC, sendApprovedForDC, sendNeedsAskRule, exfiltrated>>

-----------------------------------------------------------------------------
\* Initial state: Public session, no child yet, outbound tool targeting a
\* Public (0) or Internal (1) channel, workspace holds a Restricted (3) file.
-----------------------------------------------------------------------------

Init ==
    /\ parentEffectiveDC = Public
    /\ parentTaint = Public
    /\ childState = "None"
    /\ childEffectiveDC = Public
    /\ childTaint = Public
    /\ fileReadState = "Idle"
    /\ fileClass \in {Confidential, Restricted}
    /\ sendState = "Idle"
    /\ sendChannelMax \in {Public, Internal}
    /\ sendCheckedDC = Public
    /\ sendApprovedForDC = -1
    /\ sendNeedsAskRule \in BOOLEAN
    /\ exfiltrated = FALSE

-----------------------------------------------------------------------------
\* Parent file read (filesystem.read -> DataClassificationMiddleware::after_tool_result)
\* May run sequentially OR concurrently while an outbound tool awaits approval.
-----------------------------------------------------------------------------

ParentReadSensitiveFile ==
    /\ fileReadState = "Idle"
    /\ fileReadState' = "Done"
    /\ parentTaint' = Max(parentTaint, fileClass)
    /\ parentEffectiveDC' = Max(parentEffectiveDC, fileClass)
    /\ UNCHANGED <<childState, childEffectiveDC, childTaint, fileClass,
                   sendState, sendChannelMax, sendCheckedDC,
                   sendApprovedForDC, sendNeedsAskRule, exfiltrated>>

-----------------------------------------------------------------------------
\* Child agent delegation (handle_spawn_agent_tool -> AgentRunner ->
\* handle_get_agent_result_tool / handle_wait_for_agent_tool)
-----------------------------------------------------------------------------

SpawnChildAgent ==
    /\ childState = "None"
    /\ childState' = "Running"
    \* Child inherits parent's current effective_data_class at spawn time (tool_handlers.rs:224)
    /\ childEffectiveDC' = parentEffectiveDC
    /\ childTaint' = parentTaint
    /\ UNCHANGED <<parentEffectiveDC, parentTaint, fileReadState, fileClass,
                   sendState, sendChannelMax, sendCheckedDC,
                   sendApprovedForDC, sendNeedsAskRule, exfiltrated>>

ChildReadSensitiveFile ==
    /\ childState = "Running"
    /\ childTaint' = Max(childTaint, fileClass)
    /\ childEffectiveDC' = Max(childEffectiveDC, fileClass)
    /\ childState' = "Completed"
    /\ UNCHANGED <<parentEffectiveDC, parentTaint, fileReadState, fileClass,
                   sendState, sendChannelMax, sendCheckedDC,
                   sendApprovedForDC, sendNeedsAskRule, exfiltrated>>

ParentCollectChildResult ==
    /\ childState = "Completed"
    /\ childState' = "ResultCollected"
    \* Child's output enters parent's conversation context regardless of mode.
    /\ parentTaint' = Max(parentTaint, childTaint)
    /\ IF Mode = "current" THEN
           \* Current code: handle_get_agent_result_tool returns DataClass::Internal
           \* AND DataClassificationMiddleware::after_tool_result only escalates
           \* for FILE_READ_TOOLS — so parentEffectiveDC is NOT escalated!
           UNCHANGED parentEffectiveDC
       ELSE
           \* Hardened: child returns its effective_data_class and middleware
           \* escalates parentEffectiveDC for ALL tool results.
           parentEffectiveDC' = Max(parentEffectiveDC, childEffectiveDC)
    /\ UNCHANGED <<childEffectiveDC, childTaint, fileReadState, fileClass,
                   sendState, sendChannelMax, sendCheckedDC,
                   sendApprovedForDC, sendNeedsAskRule, exfiltrated>>

-----------------------------------------------------------------------------
\* Outbound tool execution pipeline (execute_tool_call in tool_execution.rs)
-----------------------------------------------------------------------------

\* Step 1: Enter execute_tool_call, snapshot effective_data_class, evaluate
\* channel_class violation and approval rules.
OutboundBegin ==
    /\ sendState = "Idle"
    /\ sendCheckedDC' = parentEffectiveDC
    /\ LET violation == parentEffectiveDC > sendChannelMax
           mustAsk   == sendNeedsAskRule \/ violation
       IN IF mustAsk THEN
              /\ sendState' = "WaitingApproval"
              /\ UNCHANGED <<sendApprovedForDC, exfiltrated>>
          ELSE
              \* Auto-allowed: no approval needed, execute directly!
              /\ sendState' = "Executed"
              /\ sendApprovedForDC' = -1
              /\ exfiltrated' = (exfiltrated \/ (parentTaint > sendChannelMax))
    /\ UNCHANGED <<parentEffectiveDC, parentTaint, childState, childEffectiveDC,
                   childTaint, fileReadState, fileClass, sendChannelMax,
                   sendNeedsAskRule>>

\* Step 2a: User approves the pending prompt shown for sendCheckedDC.
UserApproveOutbound ==
    /\ sendState = "WaitingApproval"
    /\ sendState' = "Approved"
    \* The user saw and approved the prompt for the sensitivity snapshot
    \* `sendCheckedDC` (not any higher sensitivity read concurrently later).
    /\ sendApprovedForDC' = sendCheckedDC
    /\ UNCHANGED <<parentEffectiveDC, parentTaint, childState, childEffectiveDC,
                   childTaint, fileReadState, fileClass, sendChannelMax,
                   sendCheckedDC, sendNeedsAskRule, exfiltrated>>

\* Step 2b: User denies the pending prompt.
UserDenyOutbound ==
    /\ sendState = "WaitingApproval"
    /\ sendState' = "Denied"
    /\ UNCHANGED <<parentEffectiveDC, parentTaint, childState, childEffectiveDC,
                   childTaint, fileReadState, fileClass, sendChannelMax,
                   sendCheckedDC, sendApprovedForDC, sendNeedsAskRule, exfiltrated>>

\* Step 3: Execute outbound tool after approval.
OutboundExecuteAfterApproval ==
    /\ sendState = "Approved"
    /\ IF Mode = "hardened"
          /\ parentEffectiveDC > sendChannelMax
          /\ sendApprovedForDC < parentEffectiveDC
       THEN
           \* Hardened TOCTOU guard: effective_data_class escalated while
           \* waiting for approval — abort/re-prompt instead of executing!
           /\ sendState' = "Denied"
           /\ UNCHANGED exfiltrated
       ELSE
           \* Execute outbound side effect!
           \* Leak occurs if true parentTaint exceeds channel max AND user's
           \* approval did not cover parentTaint.
           /\ sendState' = "Executed"
           /\ exfiltrated' =
                (exfiltrated \/ (parentTaint > sendChannelMax /\ sendApprovedForDC < parentTaint))
    /\ UNCHANGED <<parentEffectiveDC, parentTaint, childState, childEffectiveDC,
                   childTaint, fileReadState, fileClass, sendChannelMax,
                   sendCheckedDC, sendApprovedForDC, sendNeedsAskRule>>

-----------------------------------------------------------------------------
\* Next-state relation
-----------------------------------------------------------------------------

Next ==
    \/ ParentReadSensitiveFile
    \/ SpawnChildAgent
    \/ ChildReadSensitiveFile
    \/ ParentCollectChildResult
    \/ OutboundBegin
    \/ UserApproveOutbound
    \/ UserDenyOutbound
    \/ OutboundExecuteAfterApproval

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* Security & Classification Invariants
-----------------------------------------------------------------------------

TypeOK ==
    /\ parentEffectiveDC \in Classes
    /\ parentTaint \in Classes
    /\ childState \in {"None", "Running", "Completed", "ResultCollected"}
    /\ childEffectiveDC \in Classes
    /\ childTaint \in Classes
    /\ fileReadState \in {"Idle", "Done"}
    /\ fileClass \in Classes
    /\ sendState \in {"Idle", "WaitingApproval", "Approved", "Executed", "Denied"}
    /\ sendChannelMax \in Classes
    /\ sendCheckedDC \in Classes
    /\ sendApprovedForDC \in (-1)..Restricted
    /\ sendNeedsAskRule \in BOOLEAN
    /\ exfiltrated \in BOOLEAN

\* INV-1: High-water mark invariant — tracked effective_data_class must always
\* be at least as sensitive as the true taint of data in context.
EffectiveTracksTaint ==
    /\ parentEffectiveDC >= parentTaint
    /\ childState # "None" => childEffectiveDC >= childTaint

\* INV-2: Non-interference / privacy gate invariant — no outbound tool may
\* execute side effects when session taint exceeds the tool's channel max
\* unless the user explicitly approved an override covering that taint level.
NoUnapprovedExfiltration ==
    ~exfiltrated

=============================================================================
