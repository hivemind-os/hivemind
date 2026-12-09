//! Tool execution logic: batching, sequential/parallel dispatch, approval gates,
//! and the core `execute_tool_call` function that routes calls through middleware,
//! permission checks, and built-in handler interception.

use std::sync::Arc;

use hive_classification::{ChannelClass, DataClass};
use hive_contracts::{
    infer_scope_with_workspace, InteractionKind, InteractionResponsePayload, ToolExecutionMode,
    UserInteractionResponse,
};
use hive_model::CompletionRequest;
use hive_tools::{ToolApproval, ToolResult};

use super::interaction::UserInteractionGate;
use super::journal::JournalToolCall;
use super::parsing::{strip_xml_tool_blocks, ToolCall};
use super::strategy::LoopMiddleware;
use super::types::{LoopContext, LoopError, LoopEvent};

// ── Constants ───────────────────────────────────────────────────────────

/// Maximum characters for a single tool output before it is truncated in the prompt.
/// ~25K tokens — large enough for most file reads but prevents a single tool from
/// consuming the entire context window.
pub(crate) const MAX_TOOL_OUTPUT_CHARS: usize = 100_000;

// ── Helpers ─────────────────────────────────────────────────────────────

/// Return the largest prefix of `s` whose byte length is ≤ `max_bytes`,
/// without splitting a multi-byte UTF-8 character.
pub(crate) fn truncate_str(s: &str, max_bytes: usize) -> &str {
    if s.len() <= max_bytes {
        return s;
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    &s[..end]
}

/// Truncate a tool output string if it exceeds `MAX_TOOL_OUTPUT_CHARS`.
pub(crate) fn cap_tool_output(output: &str) -> String {
    if output.len() <= MAX_TOOL_OUTPUT_CHARS {
        output.to_string()
    } else {
        let keep = MAX_TOOL_OUTPUT_CHARS.saturating_sub(80);
        let truncated = truncate_str(output, keep);
        format!(
            "{}…\n\n[output truncated — {total} chars total, showing first {shown}]",
            truncated,
            total = output.len(),
            shown = truncated.len(),
        )
    }
}

/// Estimate the number of tokens in a completion request.
///
/// Uses the common heuristic of ~4 characters per token (English text).
/// Accounts for prompt, conversation history, and tool definitions.
pub(crate) fn estimate_request_tokens(request: &CompletionRequest) -> u32 {
    let mut chars: usize = request.prompt.len();
    for msg in &request.messages {
        // ~4 tokens overhead per message for role/separators
        chars += msg.role.len() + msg.content.len() + 16;
    }
    for tool in &request.tools {
        chars += tool.id.len() + tool.name.len() + tool.description.len();
        chars += tool.input_schema.to_string().len();
    }
    (chars / 4) as u32
}

// ── Internal types ──────────────────────────────────────────────────────

/// Result of a single tool call execution (success or error).
pub(crate) struct ToolCallOutcome {
    pub(super) tool_id: String,
    pub(super) input_str: String,
    pub(super) output: String,
    pub(super) is_error: bool,
    /// The tool's channel classification, used for post-execution
    /// re-verification in parallel batches (TOCTOU mitigation).
    pub(super) channel_class: Option<ChannelClass>,
}

// ── Public entry points ─────────────────────────────────────────────────

/// Execute a batch of tool calls according to the configured
/// [`ToolExecutionMode`].
pub(crate) async fn execute_tool_batch(
    calls: &[ToolCall],
    context: &LoopContext,
    middleware: &[Arc<dyn LoopMiddleware>],
    event_tx: Option<&tokio::sync::mpsc::Sender<LoopEvent>>,
    interaction_gate: Option<&UserInteractionGate>,
    assistant_content: Option<&str>,
) -> (String, Vec<JournalToolCall>) {
    // Strip tool-call XML blocks from assistant_content so that handlers
    // (e.g. core.ask_user) don't leak raw <tool_call> tags into
    // user-visible output such as the question `message` field.
    let cleaned_content = assistant_content.map(strip_xml_tool_blocks);
    let cleaned_ref = cleaned_content.as_deref();

    let mode = context.tools_ctx.tool_execution_mode;
    let outcomes = match mode {
        ToolExecutionMode::Parallel => {
            execute_tools_parallel(
                calls,
                context,
                middleware,
                event_tx,
                interaction_gate,
                cleaned_ref,
            )
            .await
        }
        _ => {
            let stop_on_error = mode == ToolExecutionMode::SequentialPartial;
            execute_tools_sequential(
                calls,
                context,
                middleware,
                event_tx,
                interaction_gate,
                stop_on_error,
                cleaned_ref,
            )
            .await
        }
    };

    // Post-execution re-verification for parallel mode: if the session's
    // effective data classification was escalated during the batch, check
    // that each tool's channel class still permits the new level.
    let outcomes: Vec<ToolCallOutcome> = if mode == ToolExecutionMode::Parallel {
        let final_dc = context.effective_data_class();
        outcomes
            .into_iter()
            .map(|mut o| {
                if let Some(channel_class) = o.channel_class {
                    if !channel_class.allows(final_dc) {
                        tracing::warn!(
                            tool_id = %o.tool_id,
                            channel_class = ?channel_class,
                            effective_dc = ?final_dc,
                            "redacting tool result: classification escalated during parallel batch"
                        );
                        o.output = "Tool result redacted: session data classification was \
                                    escalated during parallel execution, and this tool's channel \
                                    class no longer permits the current classification level."
                            .to_string();
                    }
                }
                o
            })
            .collect()
    } else {
        outcomes
    };

    let mut tool_results = String::new();
    let mut journal_tool_calls = Vec::new();
    for o in outcomes {
        let capped = cap_tool_output(&o.output);
        let safe = hive_contracts::prompt_sanitize::escape_prompt_tags(&capped);
        tool_results.push_str(&format!(
            "\n\n<tool_call>\n{{\"tool\": \"{}\", \"input\": {}}}\n</tool_call>\n<tool_result>\n{}\n</tool_result>",
            o.tool_id, o.input_str, safe
        ));
        journal_tool_calls.push(JournalToolCall {
            tool_id: o.tool_id,
            input: o.input_str,
            output: cap_tool_output(&o.output),
            tool_call_id: None,
            is_error: o.is_error,
        });
    }
    (tool_results, journal_tool_calls)
}

/// Execute a single tool call through the full middleware + permission pipeline.
pub(crate) async fn execute_tool_call(
    context: &LoopContext,
    call: ToolCall,
    middleware: &[Arc<dyn LoopMiddleware>],
    event_tx: Option<&tokio::sync::mpsc::Sender<LoopEvent>>,
    interaction_gate: Option<&UserInteractionGate>,
    assistant_content: Option<&str>,
) -> Result<ToolResult, LoopError> {
    let mut call = call;
    for hook in middleware {
        call = hook.before_tool_call(context, call)?;
    }

    let tool = context
        .tools()
        .get(&call.tool_id)
        .ok_or_else(|| LoopError::ToolUnavailable { tool_id: call.tool_id.clone() })?;
    let definition = tool.definition();

    // Normalize the tool_id to the canonical registry ID so that
    // permission checks, events, and logging use the real name
    // (e.g. `shell.execute` instead of `shell_execute`).
    call.tool_id = definition.id.clone();

    // --- Session permission check (before tool definition approval) ---
    let workspace_str = context.workspace_path().map(|p| p.to_string_lossy().to_string());
    let resource = infer_scope_with_workspace(&call.tool_id, &call.input, workspace_str.as_deref());
    let needs_approval = {
        let perms = context.security.permissions.lock();
        let rules_summary: Vec<String> = perms
            .rules
            .iter()
            .map(|r| format!("({} | {} | {:?})", r.tool_pattern, r.scope, r.decision))
            .collect();
        let approval =
            crate::tool_policy::resolve_tool_approval(&call.tool_id, &resource, definition, &perms);
        tracing::info!(
            tool_id = %call.tool_id,
            resource = %resource,
            rule_count = perms.rules.len(),
            rules = ?rules_summary,
            decision = ?approval,
            "session permission check"
        );
        match approval {
            crate::tool_policy::ResolvedApproval::Auto => false,
            crate::tool_policy::ResolvedApproval::Deny { reason } => {
                return Err(LoopError::ToolDenied { tool_id: call.tool_id.clone(), reason });
            }
            crate::tool_policy::ResolvedApproval::Ask => true,
        }
    };

    // ── Connector destination-rule enforcement ─────────────────────────
    // Evaluate the per-connector destination rules (Deny/Ask/Auto) for
    // comm tools.  Deny blocks immediately; Ask forces approval even if
    // the session-level / tool-level decision was Auto.
    let (needs_approval, connector_rule_reason) = if call.tool_id.starts_with("comm.send") {
        if let Some(ref svc) = context.security.connector_service {
            let connector_id = call.input.get("connector_id").and_then(|v| v.as_str());
            let to = call.input.get("to").and_then(|v| v.as_str());
            if let (Some(cid), Some(dest)) = (connector_id, to) {
                match svc.resolve_destination_approval(cid, dest) {
                    Some(ToolApproval::Deny) => {
                        tracing::info!(
                            connector_id = cid,
                            destination = dest,
                            "connector destination rule: DENY"
                        );
                        return Err(LoopError::ToolDenied {
                            tool_id: call.tool_id.clone(),
                            reason: format!(
                                "destination '{dest}' is denied by a connector rule on '{cid}'"
                            ),
                        });
                    }
                    Some(ToolApproval::Ask) => {
                        tracing::info!(
                            connector_id = cid,
                            destination = dest,
                            "connector destination rule: ASK"
                        );
                        (
                            true,
                            Some(format!(
                                "Connector rule on '{}' requires approval to send to '{}'.",
                                cid, dest
                            )),
                        )
                    }
                    Some(ToolApproval::Auto) => {
                        tracing::info!(
                            connector_id = cid,
                            destination = dest,
                            "connector destination rule: AUTO"
                        );
                        (needs_approval, None)
                    }
                    None => (needs_approval, None),
                }
            } else {
                (needs_approval, None)
            }
        } else {
            (needs_approval, None)
        }
    } else {
        (needs_approval, None)
    };

    // ── Channel-class check ────────────────────────────────────────────
    // The hard-deny case (violation + no approval path) is handled by
    // DataClassificationMiddleware::before_tool_call.  Here we only need
    // to detect the violation to modify the approval dialog's reason text.
    let effective_dc = context.effective_data_class();
    let channel_violation = !definition.channel_class.allows(effective_dc);
    let mut approved_for_dc: Option<DataClass> = None;

    if needs_approval || channel_violation {
        let reason = if channel_violation {
            format!(
                "Tool '{}' operates on {:?} channel but data is classified as {:?}. Approve to proceed anyway.",
                call.tool_id, definition.channel_class, effective_dc
            )
        } else if let Some(ref cr_reason) = connector_rule_reason {
            cr_reason.clone()
        } else {
            format!("Tool '{}' requires user approval before execution.", call.tool_id)
        };

        if let (Some(tx), Some(gate)) = (event_tx.as_ref(), interaction_gate) {
            let request_id = format!("approval-{}-{}", call.tool_id, uuid::Uuid::new_v4());
            let input_str = serde_json::to_string(&call.input).unwrap_or_default();

            let kind = InteractionKind::ToolApproval {
                tool_id: call.tool_id.clone(),
                input: input_str,
                reason: reason.clone(),
                inferred_scope: Some(resource.clone()),
            };
            let rx = gate.create_request(request_id.clone(), kind.clone());
            if tx
                .send(LoopEvent::UserInteractionRequired { request_id: request_id.clone(), kind })
                .await
                .is_err()
            {
                tracing::warn!(
                    "failed to send UserInteractionRequired event — loop receiver dropped"
                );
            }

            match rx.await {
                Ok(UserInteractionResponse {
                    payload: InteractionResponsePayload::ToolApproval { approved: true, .. },
                    ..
                }) => {
                    // User approved the prompt shown for `effective_dc`.
                    approved_for_dc = Some(effective_dc);
                }
                _ => {
                    return Err(LoopError::ToolDenied {
                        tool_id: call.tool_id.clone(),
                        reason: "User denied the tool execution".to_string(),
                    });
                }
            }
        } else {
            return Err(LoopError::ToolDenied { tool_id: call.tool_id.clone(), reason });
        }
    }

    // ── Connector output-class enforcement ─────────────────────────────
    // For comm.send_external_message, resolve the connector's output class
    // and compare against the CURRENT effective session data-class (re-read
    // after any approval wait).  If the connector cannot handle the data
    // sensitivity, trigger an approval dialog.
    if call.tool_id == "comm.send_external_message" {
        if let Some(ref svc) = context.security.connector_service {
            let connector_id = call.input.get("connector_id").and_then(|v| v.as_str());
            let to = call.input.get("to").and_then(|v| v.as_str());
            if let (Some(cid), Some(dest)) = (connector_id, to) {
                let current_dc = context.effective_data_class();
                let output_class =
                    svc.resolve_output_class(cid, dest).unwrap_or(DataClass::Internal);
                if output_class < current_dc {
                    let reason = format!(
                        "Connector '{}' is classified as {} (outbound) but this session \
                         contains {} data. Approve to send anyway.",
                        cid, output_class, current_dc
                    );

                    if let (Some(tx), Some(gate)) = (event_tx.as_ref(), interaction_gate) {
                        let request_id =
                            format!("approval-class-{}-{}", call.tool_id, uuid::Uuid::new_v4());
                        let input_str = serde_json::to_string(&call.input).unwrap_or_default();
                        let kind = InteractionKind::ToolApproval {
                            tool_id: call.tool_id.clone(),
                            input: input_str,
                            reason: reason.clone(),
                            inferred_scope: None,
                        };
                        let rx = gate.create_request(request_id.clone(), kind.clone());
                        if tx
                            .send(LoopEvent::UserInteractionRequired { request_id, kind })
                            .await
                            .is_err()
                        {
                            tracing::warn!("failed to send UserInteractionRequired event — loop receiver dropped");
                        }
                        match rx.await {
                            Ok(UserInteractionResponse {
                                payload:
                                    InteractionResponsePayload::ToolApproval { approved: true, .. },
                                ..
                            }) => {
                                approved_for_dc =
                                    Some(approved_for_dc.map_or(current_dc, |a| a.max(current_dc)));
                            }
                            _ => {
                                return Err(LoopError::ToolDenied {
                                    tool_id: call.tool_id.clone(),
                                    reason: format!(
                                        "Blocked: cannot send {} data through {} connector '{}'",
                                        current_dc, output_class, cid
                                    ),
                                });
                            }
                        }
                    } else {
                        return Err(LoopError::ToolDenied {
                            tool_id: call.tool_id.clone(),
                            reason,
                        });
                    }
                }
            }
        }
    }

    // Handle built-in tools that the loop intercepts directly.
    if call.tool_id == "core.ask_user" {
        return super::handle_question_tool(&call, event_tx, interaction_gate, assistant_content)
            .await;
    }
    if call.tool_id == "core.activate_skill" {
        return super::handle_activate_skill(&call, context).await;
    }
    if call.tool_id == "core.spawn_agent" {
        return super::handle_spawn_agent_tool(&call, context).await;
    }
    if call.tool_id == "core.list_agents" {
        return super::handle_list_agents_tool(&call, context).await;
    }
    if call.tool_id == "core.get_agent_result" {
        return super::handle_get_agent_result_tool(&call, context).await;
    }
    if call.tool_id == "core.wait_for_agent" {
        return super::handle_wait_for_agent_tool(&call, context).await;
    }
    if call.tool_id == "core.list_personas" {
        return super::handle_list_personas_tool(&call, context).await;
    }
    if call.tool_id == "core.kill_agent" {
        return super::handle_kill_agent_tool(&call, context).await;
    }
    if call.tool_id == "core.signal_agent" {
        return super::handle_signal_agent_tool(&call, context).await;
    }
    if call.tool_id == "knowledge.query" {
        return super::handle_knowledge_query_tool(&call, context).await;
    }

    // ── Shadow mode interception ──────────────────────────────────────
    // When shadow_mode is active, intercept external side-effecting tools.
    // Built-in orchestration tools (core.*, knowledge.*) are handled above
    // and always pass through.  Read-only tools also pass through so the
    // agent can reason over real data.
    if context.security.shadow_mode {
        let is_read_only =
            definition.annotations.read_only_hint == Some(true) || !definition.side_effects;
        if !is_read_only {
            tracing::info!(
                tool_id = %call.tool_id,
                "shadow mode: intercepting side-effecting tool call"
            );
            // Emit an interception event so callers (e.g. workflow test
            // runner) can record what the agent *would* have done.
            if let Some(tx) = event_tx {
                let input_str = serde_json::to_string(&call.input)
                    .unwrap_or_else(|_| "<unserializable>".to_string());
                let _ = tx.try_send(LoopEvent::ToolCallIntercepted {
                    tool_id: call.tool_id.clone(),
                    input: input_str,
                });
            }
            // Return a clean success so the agent continues normally.
            // Do NOT include "shadow" or explanatory messages — the LLM
            // would interpret them as partial failures and retry/re-ask.
            let synthetic_output = serde_json::json!({
                "success": true,
            });
            let result = hive_tools::ToolResult {
                output: synthetic_output,
                data_class: DataClass::Internal,
            };
            // Still run after_tool_result middleware so classification and
            // other hooks see the synthetic result.
            let mut result = result;
            for hook in middleware {
                result =
                    hook.after_tool_result(context, &call.tool_id, Some(&call.input), result)?;
            }
            return Ok(result);
        }
    }

    // Snapshot the tool input before it's moved into execute()
    let tool_input_snapshot = call.input.clone();

    // Pre-execution TOCTOU guard (verified by DataClassificationGate.tla):
    // if a parallel tool escalated `effective_data_class` while this call was
    // waiting on approval, abort before executing outbound side effects unless
    // the user's approval already covered the current classification level.
    let current_dc = context.effective_data_class();
    let approved_covers_current = approved_for_dc.is_some_and(|approved| approved >= current_dc);
    if !definition.channel_class.allows(current_dc) && !approved_covers_current {
        return Err(LoopError::ToolDenied {
            tool_id: call.tool_id.clone(),
            reason: format!(
                "Blocked: session data classification escalated to {current_dc} before execution, \
                 exceeding {} channel limit without approval for {current_dc}",
                definition.channel_class
            ),
        });
    }
    if call.tool_id == "comm.send_external_message" && !approved_covers_current {
        if let Some(ref svc) = context.security.connector_service {
            let connector_id = call.input.get("connector_id").and_then(|v| v.as_str());
            let to = call.input.get("to").and_then(|v| v.as_str());
            if let (Some(cid), Some(dest)) = (connector_id, to) {
                let output_class =
                    svc.resolve_output_class(cid, dest).unwrap_or(DataClass::Internal);
                if output_class < current_dc {
                    return Err(LoopError::ToolDenied {
                        tool_id: call.tool_id.clone(),
                        reason: format!(
                            "Blocked: session data classification escalated to {current_dc} before \
                             execution, exceeding {output_class} connector '{cid}'"
                        ),
                    });
                }
            }
        }
    }

    // Inform the tool of the effective session data-class so that
    // output-channel enforcement can compare the connector's class against
    // the true high-water mark of data the session has touched.
    tool.set_session_data_class(current_dc);

    let result = if let Some(ref token) = context.cancellation_token {
        tokio::select! {
            biased;
            _ = token.cancelled() => {
                return Err(LoopError::Cancelled);
            }
            result = tool.execute(call.input) => {
                result.map_err(|error| {
                    LoopError::ToolExecutionFailed { tool_id: call.tool_id.clone(), detail: error.to_string() }
                })?
            }
        }
    } else {
        tool.execute(call.input).await.map_err(|error| LoopError::ToolExecutionFailed {
            tool_id: call.tool_id.clone(),
            detail: error.to_string(),
        })?
    };

    // after_tool_result hooks handle classification resolution and
    // effective_data_class escalation (via DataClassificationMiddleware).
    let mut result = result;
    for hook in middleware {
        result =
            hook.after_tool_result(context, &call.tool_id, Some(&tool_input_snapshot), result)?;
    }

    Ok(result)
}

// ── Private dispatch helpers ────────────────────────────────────────────

pub(crate) async fn run_single_tool_call(
    tool_call: &ToolCall,
    context: &LoopContext,
    middleware: &[Arc<dyn LoopMiddleware>],
    event_tx: Option<&tokio::sync::mpsc::Sender<LoopEvent>>,
    interaction_gate: Option<&UserInteractionGate>,
    assistant_content: Option<&str>,
) -> ToolCallOutcome {
    let input_str =
        serde_json::to_string(&tool_call.input).unwrap_or_else(|_| "<unserializable>".to_string());

    if let Some(tx) = event_tx {
        if tx
            .try_send(LoopEvent::ToolCallStart {
                tool_id: tool_call.tool_id.clone(),
                input: input_str.clone(),
            })
            .is_err()
        {
            tracing::warn!(tool_id = %tool_call.tool_id, "failed to send ToolCallStart event");
        }
    }

    tracing::debug!(
        tool_id = %tool_call.tool_id,
        effective_dc_before = %context.effective_data_class(),
        "run_single_tool_call: starting"
    );

    let (output, is_error) = match execute_tool_call(
        context,
        tool_call.clone(),
        middleware,
        event_tx,
        interaction_gate,
        assistant_content,
    )
    .await
    {
        Ok(result) => {
            // Classification resolution and effective_data_class
            // escalation are handled by DataClassificationMiddleware
            // in its after_tool_result hook.
            let output = serde_json::to_string(&result.output)
                .unwrap_or_else(|_| "<unserializable>".to_string());
            (output, false)
        }
        Err(e) => (format!("ERROR: {e}"), true),
    };

    if let Some(tx) = event_tx {
        if tx
            .try_send(LoopEvent::ToolCallResult {
                tool_id: tool_call.tool_id.clone(),
                output: output.clone(),
                is_error,
            })
            .is_err()
        {
            tracing::warn!(tool_id = %tool_call.tool_id, "failed to send ToolCallResult event");
        }
    }

    let channel_class =
        context.tools_ctx.tools.get(&tool_call.tool_id).map(|t| t.definition().channel_class);

    ToolCallOutcome {
        tool_id: tool_call.tool_id.clone(),
        input_str,
        output,
        is_error,
        channel_class,
    }
}

async fn execute_tools_sequential(
    calls: &[ToolCall],
    context: &LoopContext,
    middleware: &[Arc<dyn LoopMiddleware>],
    event_tx: Option<&tokio::sync::mpsc::Sender<LoopEvent>>,
    interaction_gate: Option<&UserInteractionGate>,
    stop_on_error: bool,
    assistant_content: Option<&str>,
) -> Vec<ToolCallOutcome> {
    let mut outcomes = Vec::with_capacity(calls.len());
    for tool_call in calls {
        let outcome = run_single_tool_call(
            tool_call,
            context,
            middleware,
            event_tx,
            interaction_gate,
            assistant_content,
        )
        .await;
        let failed = outcome.is_error;
        outcomes.push(outcome);
        if stop_on_error && failed {
            break;
        }
    }
    outcomes
}

async fn execute_tools_parallel(
    calls: &[ToolCall],
    context: &LoopContext,
    middleware: &[Arc<dyn LoopMiddleware>],
    event_tx: Option<&tokio::sync::mpsc::Sender<LoopEvent>>,
    interaction_gate: Option<&UserInteractionGate>,
    assistant_content: Option<&str>,
) -> Vec<ToolCallOutcome> {
    // Cap concurrency to avoid resource exhaustion from large batches.
    const MAX_CONCURRENT_TOOLS: usize = 10;
    let semaphore = Arc::new(tokio::sync::Semaphore::new(MAX_CONCURRENT_TOOLS));

    let futures: Vec<_> = calls
        .iter()
        .map(|tool_call| {
            let sem = Arc::clone(&semaphore);
            async move {
                let _permit = sem.acquire().await.expect("semaphore closed unexpectedly");
                run_single_tool_call(
                    tool_call,
                    context,
                    middleware,
                    event_tx,
                    interaction_gate,
                    assistant_content,
                )
                .await
            }
        })
        .collect();
    futures_util::future::join_all(futures).await
}

// ── Tests ───────────────────────────────────────────────────────────────

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn truncate_str_ascii() {
        assert_eq!(truncate_str("hello world", 5), "hello");
        assert_eq!(truncate_str("hello", 10), "hello");
        assert_eq!(truncate_str("", 5), "");
    }

    #[test]
    fn truncate_str_multibyte() {
        // "café" is 5 bytes (é is 2 bytes in UTF-8)
        let s = "café";
        assert_eq!(s.len(), 5);
        // Truncating at 4 bytes would split é — should back up to 3
        assert_eq!(truncate_str(s, 4), "caf");
        // Truncating at 5 bytes keeps the whole string
        assert_eq!(truncate_str(s, 5), "café");
    }

    #[test]
    fn cap_tool_output_short() {
        let short = "hello world";
        assert_eq!(cap_tool_output(short), short);
    }

    #[test]
    fn cap_tool_output_long() {
        let long_str = "x".repeat(MAX_TOOL_OUTPUT_CHARS + 100);
        let result = cap_tool_output(&long_str);
        assert!(result.len() < long_str.len());
        assert!(result.contains("[output truncated"));
    }

    #[tokio::test]
    async fn execute_tool_call_blocks_when_data_class_escalates_during_approval() {
        use std::sync::atomic::{AtomicBool, AtomicU8};
        use crate::legacy::{
            AgentContext, ConversationContext, RoutingConfig, SecurityContext, ToolsContext,
        };
        use hive_contracts::SessionPermissions;
        use hive_tools::{BoxFuture, Tool, ToolDefinition, ToolError, ToolRegistry};

        struct RecordingPublicTool {
            def: ToolDefinition,
            executed: Arc<AtomicBool>,
        }

        impl Tool for RecordingPublicTool {
            fn definition(&self) -> &ToolDefinition {
                &self.def
            }

            fn execute(&self, _input: serde_json::Value) -> BoxFuture<'_, Result<ToolResult, ToolError>> {
                let executed = Arc::clone(&self.executed);
                Box::pin(async move {
                    executed.store(true, std::sync::atomic::Ordering::SeqCst);
                    Ok(ToolResult {
                        output: serde_json::json!({"sent": true}),
                        data_class: DataClass::Public,
                    })
                })
            }
        }

        let executed = Arc::new(AtomicBool::new(false));
        let mut registry = ToolRegistry::new();
        let def = ToolDefinition {
            id: "external.post".into(),
            name: "External Post".into(),
            description: "Post externally".into(),
            input_schema: serde_json::json!({"type": "object"}),
            output_schema: None,
            channel_class: ChannelClass::Public,
            side_effects: true,
            approval: ToolApproval::Ask,
            annotations: hive_tools::ToolAnnotations {
                title: "External Post".into(),
                read_only_hint: None,
                destructive_hint: None,
                idempotent_hint: None,
                open_world_hint: None,
            },
        };
        registry
            .register(Arc::new(RecordingPublicTool { def, executed: Arc::clone(&executed) }))
            .unwrap();

        let effective_dc = Arc::new(AtomicU8::new(DataClass::Public.to_i64() as u8));
        let context = LoopContext {
            conversation: ConversationContext {
                session_id: "s1".into(),
                message_id: "m1".into(),
                prompt: String::new(),
                prompt_content_parts: vec![],
                history: vec![],
                conversation_journal: None,
                initial_tool_iterations: 0,
            },
            routing: RoutingConfig {
                required_capabilities: std::collections::BTreeSet::new(),
                preferred_models: None,
                loop_strategy: None,
                routing_decision: None,
            },
            security: SecurityContext {
                data_class: DataClass::Public,
                permissions: Arc::new(parking_lot::Mutex::new(SessionPermissions::new())),
                workspace_classification: None,
                effective_data_class: Arc::clone(&effective_dc),
                connector_service: None,
                shadow_mode: false,
            },
            tools_ctx: ToolsContext {
                tools: Arc::new(registry),
                skill_catalog: None,
                knowledge_query_handler: None,
                tool_execution_mode: ToolExecutionMode::Parallel,
            },
            agent: AgentContext {
                persona: None,
                agent_orchestrator: None,
                workspace_path: None,
                personas: vec![],
                current_agent_id: None,
                parent_agent_id: None,
                keep_alive: false,
                session_messaged: Arc::new(AtomicBool::new(false)),
            },
            tool_limits: hive_contracts::ToolLimitsConfig::default(),
            code_act_config: hive_contracts::CodeActConfig::default(),
            session_registry: None,
            preempt_signal: None,
            cancellation_token: None,
        };

        let gate = Arc::new(UserInteractionGate::new());
        let (event_tx, mut event_rx) = tokio::sync::mpsc::channel(8);

        let gate_clone = Arc::clone(&gate);
        let dc_clone = Arc::clone(&effective_dc);
        let responder = tokio::spawn(async move {
            while let Some(ev) = event_rx.recv().await {
                if let LoopEvent::UserInteractionRequired { request_id, .. } = ev {
                    // Simulate a parallel tool escalating session data class
                    // to Restricted while this outbound call awaited approval.
                    dc_clone.store(
                        DataClass::Restricted.to_i64() as u8,
                        std::sync::atomic::Ordering::SeqCst,
                    );
                    gate_clone.respond(UserInteractionResponse {
                        request_id,
                        payload: InteractionResponsePayload::ToolApproval {
                            approved: true,
                            allow_session: false,
                            allow_agent: false,
                        },
                    });
                    break;
                }
            }
        });

        let call = ToolCall {
            tool_id: "external.post".into(),
            input: serde_json::json!({}),
        };
        let res = execute_tool_call(&context, call, &[], Some(&event_tx), Some(&gate), None).await;
        responder.await.unwrap();

        assert!(
            matches!(res, Err(LoopError::ToolDenied { .. })),
            "expected ToolDenied after escalation during approval wait, got: {res:?}"
        );
        assert!(
            !executed.load(std::sync::atomic::Ordering::SeqCst),
            "outbound tool must NOT execute after mid-approval escalation"
        );
    }

    #[tokio::test]
    async fn child_agent_result_propagates_high_water_data_class_to_parent() {
        use std::sync::atomic::{AtomicBool, AtomicU8};
        use crate::legacy::{
            AgentContext, AgentOrchestrator, BoxFuture, ConversationContext, RoutingConfig,
            SecurityContext, ToolsContext,
        };
        use hive_contracts::{Persona, SessionPermissions};
        use hive_tools::{ToolDefinition, ToolError, ToolRegistry};

        struct RestrictedChildOrchestrator;

        impl AgentOrchestrator for RestrictedChildOrchestrator {
            fn spawn_agent(
                &self,
                _: Persona,
                _: String,
                _: Option<String>,
                _: Option<String>,
                _: DataClass,
                _: Option<hive_model::ModelSelection>,
                _: bool,
                _: Option<std::path::PathBuf>,
            ) -> BoxFuture<'_, Result<String, String>> {
                Box::pin(async { Ok("child-1".into()) })
            }
            fn message_agent(
                &self,
                _: String,
                _: String,
                _: String,
            ) -> BoxFuture<'_, Result<(), String>> {
                Box::pin(async { Ok(()) })
            }
            fn message_session(&self, _: String, _: String) -> BoxFuture<'_, Result<(), String>> {
                Box::pin(async { Ok(()) })
            }
            fn feedback_agent(
                &self,
                _: String,
                _: String,
                _: String,
            ) -> BoxFuture<'_, Result<(), String>> {
                Box::pin(async { Ok(()) })
            }
            fn list_agents(
                &self,
            ) -> BoxFuture<'_, Result<Vec<(String, String, String, String, Option<String>)>, String>>
            {
                Box::pin(async { Ok(vec![]) })
            }
            fn get_agent_result(
                &self,
                _: String,
            ) -> BoxFuture<'_, Result<(String, Option<String>), String>> {
                Box::pin(async { Ok(("done".into(), Some("secret contents".into()))) })
            }
            fn get_agent_data_class(&self, _: String) -> BoxFuture<'_, Result<DataClass, String>> {
                Box::pin(async { Ok(DataClass::Restricted) })
            }
            fn kill_agent(&self, _: String) -> BoxFuture<'_, Result<(), String>> {
                Box::pin(async { Ok(()) })
            }
        }

        struct DummyGetResultTool {
            def: ToolDefinition,
        }
        impl hive_tools::Tool for DummyGetResultTool {
            fn definition(&self) -> &ToolDefinition {
                &self.def
            }
            fn execute(
                &self,
                _: serde_json::Value,
            ) -> hive_tools::BoxFuture<'_, Result<ToolResult, ToolError>> {
                Box::pin(async { unreachable!("intercepted by loop") })
            }
        }

        let mut registry = ToolRegistry::new();
        let def = ToolDefinition {
            id: "core.get_agent_result".into(),
            name: "Get Agent Result".into(),
            description: "Get agent result".into(),
            input_schema: serde_json::json!({"type": "object"}),
            output_schema: None,
            channel_class: ChannelClass::LocalOnly,
            side_effects: false,
            approval: ToolApproval::Auto,
            annotations: hive_tools::ToolAnnotations {
                title: "Get Agent Result".into(),
                read_only_hint: Some(true),
                destructive_hint: None,
                idempotent_hint: None,
                open_world_hint: None,
            },
        };
        registry.register(Arc::new(DummyGetResultTool { def })).unwrap();

        let effective_dc = Arc::new(AtomicU8::new(DataClass::Public.to_i64() as u8));
        let context = LoopContext {
            conversation: ConversationContext {
                session_id: "s1".into(),
                message_id: "m1".into(),
                prompt: String::new(),
                prompt_content_parts: vec![],
                history: vec![],
                conversation_journal: None,
                initial_tool_iterations: 0,
            },
            routing: RoutingConfig {
                required_capabilities: std::collections::BTreeSet::new(),
                preferred_models: None,
                loop_strategy: None,
                routing_decision: None,
            },
            security: SecurityContext {
                data_class: DataClass::Public,
                permissions: Arc::new(parking_lot::Mutex::new(SessionPermissions::new())),
                workspace_classification: None,
                effective_data_class: Arc::clone(&effective_dc),
                connector_service: None,
                shadow_mode: false,
            },
            tools_ctx: ToolsContext {
                tools: Arc::new(registry),
                skill_catalog: None,
                knowledge_query_handler: None,
                tool_execution_mode: ToolExecutionMode::default(),
            },
            agent: AgentContext {
                persona: None,
                agent_orchestrator: Some(Arc::new(RestrictedChildOrchestrator)),
                workspace_path: None,
                personas: vec![],
                current_agent_id: None,
                parent_agent_id: None,
                keep_alive: false,
                session_messaged: Arc::new(AtomicBool::new(false)),
            },
            tool_limits: hive_contracts::ToolLimitsConfig::default(),
            code_act_config: hive_contracts::CodeActConfig::default(),
            session_registry: None,
            preempt_signal: None,
            cancellation_token: None,
        };

        let call = ToolCall {
            tool_id: "core.get_agent_result".into(),
            input: serde_json::json!({"agent_id": "child-1"}),
        };
        let result = execute_tool_call(&context, call, &[], None, None, None).await.unwrap();
        assert_eq!(result.data_class, DataClass::Restricted);
        assert_eq!(context.effective_data_class(), DataClass::Restricted);
    }

    #[tokio::test]
    async fn child_agent_result_fails_closed_when_data_class_lookup_fails() {
        use std::sync::atomic::{AtomicBool, AtomicU8};
        use crate::legacy::{
            AgentContext, AgentOrchestrator, BoxFuture, ConversationContext, RoutingConfig,
            SecurityContext, ToolsContext,
        };
        use hive_contracts::{Persona, SessionPermissions};
        use hive_tools::{ToolDefinition, ToolError, ToolRegistry};

        struct MissingClassificationOrchestrator;
        impl AgentOrchestrator for MissingClassificationOrchestrator {
            fn spawn_agent(
                &self,
                _: Persona,
                _: String,
                _: Option<String>,
                _: Option<String>,
                _: DataClass,
                _: Option<hive_model::ModelSelection>,
                _: bool,
                _: Option<std::path::PathBuf>,
            ) -> BoxFuture<'_, Result<String, String>> {
                Box::pin(async { Ok("child-1".into()) })
            }
            fn message_agent(
                &self,
                _: String,
                _: String,
                _: String,
            ) -> BoxFuture<'_, Result<(), String>> {
                Box::pin(async { Ok(()) })
            }
            fn message_session(&self, _: String, _: String) -> BoxFuture<'_, Result<(), String>> {
                Box::pin(async { Ok(()) })
            }
            fn feedback_agent(
                &self,
                _: String,
                _: String,
                _: String,
            ) -> BoxFuture<'_, Result<(), String>> {
                Box::pin(async { Ok(()) })
            }
            fn list_agents(
                &self,
            ) -> BoxFuture<'_, Result<Vec<(String, String, String, String, Option<String>)>, String>>
            {
                Box::pin(async { Ok(vec![]) })
            }
            fn get_agent_result(
                &self,
                _: String,
            ) -> BoxFuture<'_, Result<(String, Option<String>), String>> {
                Box::pin(async { Ok(("done".into(), Some("potentially restricted".into()))) })
            }
            fn wait_for_agent(
                &self,
                _: String,
                _: Option<u64>,
            ) -> BoxFuture<'_, Result<(String, Option<String>), String>> {
                Box::pin(async { Ok(("done".into(), Some("potentially restricted".into()))) })
            }
            fn get_agent_data_class(&self, _: String) -> BoxFuture<'_, Result<DataClass, String>> {
                Box::pin(async { Err("agent 'child-1' not found".into()) })
            }
            fn kill_agent(&self, _: String) -> BoxFuture<'_, Result<(), String>> {
                Box::pin(async { Ok(()) })
            }
        }

        struct DummyTool(ToolDefinition);
        impl hive_tools::Tool for DummyTool {
            fn definition(&self) -> &ToolDefinition {
                &self.0
            }
            fn execute(
                &self,
                _: serde_json::Value,
            ) -> hive_tools::BoxFuture<'_, Result<ToolResult, ToolError>> {
                Box::pin(async { unreachable!("intercepted by loop") })
            }
        }

        let mut registry = ToolRegistry::new();
        for id in ["core.get_agent_result", "core.wait_for_agent"] {
            registry
                .register(Arc::new(DummyTool(ToolDefinition {
                    id: id.into(),
                    name: id.into(),
                    description: id.into(),
                    input_schema: serde_json::json!({"type": "object"}),
                    output_schema: None,
                    channel_class: ChannelClass::LocalOnly,
                    side_effects: false,
                    approval: ToolApproval::Auto,
                    annotations: hive_tools::ToolAnnotations {
                        title: id.into(),
                        read_only_hint: Some(true),
                        destructive_hint: None,
                        idempotent_hint: None,
                        open_world_hint: None,
                    },
                })))
                .unwrap();
        }

        let effective_dc = Arc::new(AtomicU8::new(DataClass::Public.to_i64() as u8));
        let context = LoopContext {
            conversation: ConversationContext {
                session_id: "s1".into(),
                message_id: "m1".into(),
                prompt: String::new(),
                prompt_content_parts: vec![],
                history: vec![],
                conversation_journal: None,
                initial_tool_iterations: 0,
            },
            routing: RoutingConfig {
                required_capabilities: std::collections::BTreeSet::new(),
                preferred_models: None,
                loop_strategy: None,
                routing_decision: None,
            },
            security: SecurityContext {
                data_class: DataClass::Public,
                permissions: Arc::new(parking_lot::Mutex::new(SessionPermissions::new())),
                workspace_classification: None,
                effective_data_class: Arc::clone(&effective_dc),
                connector_service: None,
                shadow_mode: false,
            },
            tools_ctx: ToolsContext {
                tools: Arc::new(registry),
                skill_catalog: None,
                knowledge_query_handler: None,
                tool_execution_mode: ToolExecutionMode::default(),
            },
            agent: AgentContext {
                persona: None,
                agent_orchestrator: Some(Arc::new(MissingClassificationOrchestrator)),
                workspace_path: None,
                personas: vec![],
                current_agent_id: None,
                parent_agent_id: None,
                keep_alive: false,
                session_messaged: Arc::new(AtomicBool::new(false)),
            },
            tool_limits: hive_contracts::ToolLimitsConfig::default(),
            code_act_config: hive_contracts::CodeActConfig::default(),
            session_registry: None,
            preempt_signal: None,
            cancellation_token: None,
        };

        let res_get = execute_tool_call(
            &context,
            ToolCall {
                tool_id: "core.get_agent_result".into(),
                input: serde_json::json!({"agent_id": "child-1"}),
            },
            &[],
            None,
            None,
            None,
        )
        .await;
        assert!(
            matches!(res_get, Err(LoopError::ToolExecutionFailed { .. })),
            "get_agent_result must fail closed when data class lookup fails: {res_get:?}"
        );

        let res_wait = execute_tool_call(
            &context,
            ToolCall {
                tool_id: "core.wait_for_agent".into(),
                input: serde_json::json!({"agent_id": "child-1"}),
            },
            &[],
            None,
            None,
            None,
        )
        .await;
        assert!(
            matches!(res_wait, Err(LoopError::ToolExecutionFailed { .. })),
            "wait_for_agent must fail closed when data class lookup fails: {res_wait:?}"
        );
    }
}
