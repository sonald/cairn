//! Cairn's AI helper. One process per app; Cairn talks to it over stdin/stdout,
//! one JSON object per line. The helper keeps each conversation's history
//! (including provider-specific reasoning and signatures) and streams one
//! model round per request; Cairn runs the tools and decides when to stop.
//!
//! TLA+ specs: specs/tla/AIRunProtocol.tla (rounds and history), specs/tla/AIRetry.tla (sending a round again)
//!
//! In (Cairn → helper):
//!   {"type":"ask","conversation":ID,"config":{"protocol":"openai"|"anthropic"|"chatgpt","base_url":S,"model":S,"api_key":S},
//!    "system":S,"tools":[{"name":S,"description":S,"schema":{...}}],"text":S,"trim_above":N,"resend":BOOL}
//!       Creates the conversation on first use (system and tools are fixed then), appends the user text
//!       and runs a round. When the last round's input passed `trim_above` tokens, every earlier tool
//!       result is first replaced by a note saying how to get it back (see `trim`). A first round the
//!       provider rejects as too long is trimmed and sent once more. With `resend`, a round of this
//!       question that the service answers with a 5xx is sent again after a wait (see `resend_wait`).
//!       Neither happens once the round has sent "text" or "reasoning".
//!   {"type":"tool_results","conversation":ID,"results":[{"call_id":S,"content":S}]}
//!       Appends the results of the last round's calls as one message and runs the next round.
//!   Both may carry "round":N, which every event of that round echoes, so late events of a cancelled
//!   round can be told apart.
//!   {"type":"cancel","conversation":ID}   Stops the running round; the conversation stays usable.
//!   {"type":"close","conversation":ID}    Stops it and forgets it.
//!   {"type":"list_models","conversation":ID,"config":{...}}   Asks the endpoint which models it offers
//!       (`model` may be empty); answered with one "models" or "error" event under that ID.
//!
//! Out (helper → Cairn), each carrying "conversation" and "round":
//!   {"type":"text","delta":S} · {"type":"reasoning","delta":S}
//!   {"type":"tool_calls","calls":[{"call_id":S,"name":S,"arguments":{...}}],
//!    "input_tokens":N,"cached_tokens":N,"output_tokens":N}                   round ended, run these
//!       `input_tokens` counts everything the round sent, `cached_tokens` the part of it read from
//!       the provider's cache; all are 0 when the provider reports no usage.
//!   {"type":"done","input_tokens":N,"cached_tokens":N,"output_tokens":N}      round ended with the answer
//!   {"type":"models","models":[S]}                                           answer to list_models, sorted
//!   {"type":"error","message":S}
//!       A reply cut off at the output limit also carries the three token counts: it was paid for.
//!       No other error does: a rejected request used nothing, and what a stream that broke off or
//!       a cancelled round used is not known.
//!
//! The API key lives only in memory, for the conversation it came with; nothing is written to disk.
//!
//! `cairn-ai script` is another program: it runs one Python script and exits (see script.rs).

mod script;

use futures::StreamExt;
use genai::adapter::AdapterKind;
use genai::chat::{
    CacheControl, ChatMessage, ChatOptions, ChatRequest, ChatRole, ChatStreamEvent, ContentPart, StopReason, Tool, ToolResponse,
};
use genai::resolver::{AuthData, Endpoint, ProviderConfig, ServiceTargetResolver};
use genai::{Client, ModelIden, ServiceTarget};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{Mutex, mpsc};
use tokio::task::JoinHandle;

#[derive(Deserialize, Clone)]
struct Config {
    protocol: String,
    base_url: String,
    #[serde(default)]
    model: String,
    api_key: String,
}

#[derive(Deserialize)]
struct ToolSpec {
    name: String,
    description: String,
    schema: Value,
}

#[derive(Deserialize)]
struct ToolResult {
    call_id: String,
    content: String,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum Request {
    Ask {
        conversation: String,
        config: Config,
        #[serde(default)]
        system: String,
        #[serde(default)]
        tools: Vec<ToolSpec>,
        text: String,
        #[serde(default)]
        round: u64,
        trim_above: Option<i32>,
        #[serde(default)]
        resend: bool,
    },
    ToolResults {
        conversation: String,
        results: Vec<ToolResult>,
        #[serde(default)]
        round: u64,
    },
    Cancel {
        conversation: String,
    },
    Close {
        conversation: String,
    },
    ListModels {
        conversation: String,
        config: Config,
    },
}

struct Conversation {
    config: Config,
    request: ChatRequest,
    round: Option<JoinHandle<()>>,
    /// Input tokens of the last round that finished.
    last_input: i32,
    /// Whether a round the service could not take is sent again.
    resend: bool,
}

type Conversations = Arc<Mutex<HashMap<String, Conversation>>>;
type Out = mpsc::UnboundedSender<Option<Value>>;

/// Follows the official SDKs' base-URL conventions: OpenAI-compatible bases
/// already end in the version (`…/v1`, or DeepSeek's bare host); Anthropic
/// bases are the host, and the helper adds `/v1/`.
fn endpoint(config: &Config) -> String {
    // A ChatGPT sign-in token is only ever sent to OpenAI's own API.
    if config.protocol == "chatgpt" {
        return "https://api.openai.com/v1/".to_string();
    }
    let base = config.base_url.trim().trim_end_matches('/');
    if config.protocol == "anthropic" && !base.ends_with("/v1") {
        format!("{base}/v1/")
    } else {
        format!("{base}/")
    }
}

fn adapter_kind(config: &Config) -> AdapterKind {
    match config.protocol.as_str() {
        "anthropic" => AdapterKind::Anthropic,
        // A ChatGPT plan is used through the Responses API only.
        "chatgpt" => AdapterKind::OpenAIResp,
        // From GPT-5.4 on, OpenAI's Chat Completions takes tools only with reasoning off; the
        // Responses API carries the model's reasoning from one tool call to the next.
        _ if config.base_url.trim().starts_with("https://api.openai.com/") => AdapterKind::OpenAIResp,
        _ => AdapterKind::OpenAI,
    }
}

fn client(config: &Config) -> genai::Result<Client> {
    let kind = adapter_kind(config);
    let endpoint = endpoint(config);
    let key = config.api_key.clone();
    let resolver = ServiceTargetResolver::from_resolver_fn(
        move |target: ServiceTarget| -> Result<ServiceTarget, genai::resolver::Error> {
            Ok(ServiceTarget {
                endpoint: Endpoint::from_owned(endpoint.clone()),
                auth: AuthData::from_single(key.clone()),
                model: ModelIden::new(kind, target.model.model_name),
            })
        },
    );
    Client::builder().with_service_target_resolver(resolver).build()
}

fn send(out: &Out, conversation: &str, round: u64, mut event: Value) {
    event["conversation"] = json!(conversation);
    event["round"] = json!(round);
    let _ = out.send(Some(event));
}

/// The conversation, if the calling task is still its running round. `abort()` stops a task only
/// at its next yield, so a round that a later ask, cancel or close replaced can still get the
/// lock; it must leave the history and the new round's handle alone.
fn owned_by_this_round<'a>(map: &'a mut HashMap<String, Conversation>, id: &str) -> Option<&'a mut Conversation> {
    map.get_mut(id).filter(|c| c.round.as_ref().is_some_and(|round| round.id() == tokio::task::id()))
}

/// What every round of conversation `id` asks for besides its messages.
fn chat_options(config: &Config, id: &str) -> ChatOptions {
    let mut options = ChatOptions::default()
        .with_capture_content(true)
        .with_capture_tool_calls(true)
        .with_capture_reasoning_content(true)
        .with_capture_usage(true);
    // Anthropic requires a limit, and thinking counts against it: at 8192 a
    // long answer or tool call was cut off mid-way. Every current Claude model
    // allows at least 32000.
    if config.protocol == "anthropic" {
        options = options.with_max_tokens(32000);
    }
    // The ChatGPT plan route is reported to pick the prompt cache by a `session_id`
    // header, not by the body's `prompt_cache_key`; with the key alone, 64 guide runs
    // read 6% of their input from the cache (2026-12-23). The key stays because without
    // it genai asks for `prompt_cache_options`, which that route rejects (400 on
    // gpt-6.2-sol, 2026-11-22).
    // With an API key too, genai turns the automatic cache off unless a key is given.
    if adapter_kind(config) == AdapterKind::OpenAIResp {
        options = options.with_prompt_cache_key(id);
    }
    if config.protocol == "chatgpt" {
        options = options.with_extra_headers(("session_id", id));
    } else if adapter_kind(config) == AdapterKind::OpenAIResp {
        // genai asks for a reasoning summary, which OpenAI refuses to organizations it has not
        // verified. The encrypted reasoning the next round needs comes without asking.
        options = options.with_extra_body(json!({"reasoning": null, "include": null}));
    }
    options
}

/// Streams one round and records the assistant's turn in the history.
async fn run_round(conversations: Conversations, out: Out, id: String, round: u64) {
    let send = |out: &Out, id: &str, event: Value| send(out, id, round, event);
    let (config, user_round, resend) = {
        let mut map = conversations.lock().await;
        let Some(conversation) = owned_by_this_round(&mut map, &id) else { return };
        let last = conversation.request.messages.last();
        (conversation.config.clone(), last.is_some_and(|m| matches!(m.role, ChatRole::User)), conversation.resend)
    };
    let mut trimmed = false;
    let mut waits = RESEND_WAITS.iter().filter(|_| resend);
    let end = loop {
        let mut shown = false;
        let reply = stream_round(&conversations, &id, &config, |event| {
            shown = true;
            send(&out, &id, event);
        });
        let message = match reply.await {
            Ok(Some(end)) => break end,
            Ok(None) => "the stream ended without a final event".to_string(),
            // What was shown cannot be taken back: the round's text would come twice, while the
            // history keeps it once. So no failure after it is a reason to send the round again.
            Err(error) if shown => error.to_string(),
            // A question's first round may carry a long history: clear the old tool results
            // and try once more. Later rounds would need the current round's thinking edited.
            Err(error) if !trimmed && user_round && too_long(&error) => {
                trimmed = true;
                let mut map = conversations.lock().await;
                let Some(conversation) = owned_by_this_round(&mut map, &id) else { return };
                trim(&mut conversation.request, &config.protocol);
                continue;
            }
            Err(error) => match waits.next().and_then(|&wait| resend_wait(&error, wait)) {
                Some(wait) => {
                    tokio::time::sleep(wait).await;
                    continue;
                }
                None => error.to_string(),
            },
        };
        // A round that was replaced has nothing left to say.
        if rollback_failed_round(&conversations, &id).await {
            send(&out, &id, json!({"type": "error", "message": message}));
        }
        return;
    };
    let usage = end.captured_usage.clone();
    let tokens = |f: fn(&genai::chat::Usage) -> Option<i32>| usage.as_ref().and_then(f).unwrap_or(0);
    let cached = tokens(|u| u.prompt_tokens_details.as_ref().and_then(|d| d.cached_tokens));
    let truncated = matches!(end.captured_stop_reason, Some(StopReason::MaxTokens(_)));
    let calls: Vec<Value> = end
        .captured_tool_calls()
        .unwrap_or_default()
        .into_iter()
        .map(|call| json!({"call_id": call.call_id, "name": call.fn_name, "arguments": call.fn_arguments}))
        .collect();
    let message = if calls.is_empty() {
        let reasoning = end.captured_reasoning_content.clone();
        end.captured_into_first_text().map(|text| ChatMessage::assistant(text).with_reasoning_content(reasoning))
    } else {
        end.into_assistant_message_for_tool_use()
    };
    let record_message = !(truncated && !calls.is_empty());
    {
        let mut map = conversations.lock().await;
        let Some(conversation) = owned_by_this_round(&mut map, &id) else { return };
        if record_message {
            if let Some(message) = message {
                conversation.request.messages.push(message);
            }
        } else {
            drop_unanswered_tail(&mut conversation.request);
        }
        conversation.round = None;
        conversation.last_input = tokens(|u| u.prompt_tokens);
    }
    let mut event = if truncated {
        // Streamed text remains visible. A cut-off tool call must not run;
        // the next ask drops the unanswered call.
        json!({"type": "error", "message": "the model's reply was cut off at the output limit"})
    } else if calls.is_empty() {
        json!({"type": "done"})
    } else {
        json!({"type": "tool_calls", "calls": calls})
    };
    event["input_tokens"] = json!(tokens(|u| u.prompt_tokens));
    event["cached_tokens"] = json!(cached);
    event["output_tokens"] = json!(tokens(|u| u.completion_tokens));
    send(&out, &id, event);
}

/// Sends the conversation as it is now and forwards text and reasoning as they come. None also when
/// the calling task is no longer the conversation's running round: then nothing is sent.
async fn stream_round(
    conversations: &Conversations, id: &str, config: &Config, send: impl FnMut(Value),
) -> genai::Result<Option<genai::chat::StreamEnd>> {
    let (client, options) = (client(config)?, chat_options(config, id));
    let mut map = conversations.lock().await;
    let Some(conversation) = owned_by_this_round(&mut map, id) else { return Ok(None) };
    let mut request = conversation.request.clone();
    if config.protocol == "anthropic" {
        mark_cache_breakpoints(&mut request);
    }
    let response = client.exec_chat_stream(&config.model, request, Some(&options)).await?;
    let mut reply = std::pin::pin!(forward(response, send));
    // genai sends the request when its stream is first read. The lock is held until then, so an
    // ask, cancel or close comes either before the check above, and nothing is sent, or after the
    // request went out. Neither line waits for the network.
    let first = futures::poll!(reply.as_mut());
    drop(map);
    match first {
        std::task::Poll::Ready(end) => end,
        std::task::Poll::Pending => reply.await,
    }
}

/// Sends on what a reply streams. Returns its final event, or None when the stream stopped before it.
async fn forward(
    response: genai::chat::ChatStreamResponse, mut send: impl FnMut(Value),
) -> genai::Result<Option<genai::chat::StreamEnd>> {
    // When a Responses stream just stops, genai makes up its final event. Only that one has no
    // stop reason; without this check, half an answer looks finished (2026-12-25).
    let made_up = |end: &genai::chat::StreamEnd| {
        response.model_iden.adapter_kind == AdapterKind::OpenAIResp && end.captured_stop_reason.is_none()
    };
    let mut stream = response.stream;
    while let Some(event) = stream.next().await {
        match event? {
            ChatStreamEvent::Chunk(chunk) => send(json!({"type": "text", "delta": chunk.content})),
            ChatStreamEvent::ReasoningChunk(chunk) => send(json!({"type": "reasoning", "delta": chunk.content})),
            ChatStreamEvent::End(end) => return Ok(Some(end).filter(|end| !made_up(end))),
            _ => {}
        }
    }
    Ok(None)
}

/// Anthropic caches a prefix only up to a marked block. Marks the last two messages Cairn sent:
/// the newest stores this round's prefix, the one before finds the last round's even when many
/// parallel results came between (Claude looks back only 20 blocks from a mark). The marks go on
/// the copy that is sent, so the history stays free of them.
fn mark_cache_breakpoints(request: &mut ChatRequest) {
    let sent = request.messages.iter_mut().rev().filter(|m| matches!(m.role, ChatRole::User | ChatRole::Tool));
    for message in sent.take(2) {
        message.options = Some(CacheControl::Ephemeral.into());
    }
}

/// The refusal a service sent instead of a reply. A stream wraps it in an error of its own.
fn refusal(error: &genai::Error) -> &genai::Error {
    match error {
        genai::Error::WebStream { error: inner, .. } => inner.downcast_ref().unwrap_or(error),
        error => error,
    }
}

/// Whether the provider refused the request for being longer than the model's context: with a
/// status that blames the request, or, as a stream can, after a 200. The words alone do not say it;
/// a service that is down or wants a pause may use them too.
/// ponytail: matched on the error text, which genai passes through; add a phrase when a
/// provider words it differently.
fn too_long(error: &genai::Error) -> bool {
    if refusal(error).status().is_some_and(|status| ![400, 413, 422].contains(&status.as_u16())) {
        return false;
    }
    let message = error.to_string().to_lowercase();
    ["prompt is too long", "context length", "context_length", "context window", "maximum context"]
        .iter()
        .any(|phrase| message.contains(phrase))
}

/// How long to wait before each time a round is sent again; OpenAI's own client tries twice too.
/// One 503 on the ChatGPT plan ended a question after 11 rounds of lookups (2026-12-25).
const RESEND_WAITS: [Duration; 2] =
    if cfg!(test) { [Duration::from_millis(1); 2] } else { [Duration::from_secs(2), Duration::from_secs(8)] };

/// The wait before sending a round again that failed with `error`: `wait`, or longer if the service
/// asks for it. None when the round should fail: only a 5xx says that the trouble is the service's
/// and may pass.
/// ponytail: an error inside a stream (Anthropic's `overloaded_error`) carries no status and fails.
fn resend_wait(error: &genai::Error, wait: Duration) -> Option<Duration> {
    let error = refusal(error);
    if !error.status()?.is_server_error() {
        return None;
    }
    let header = |name: &str| error.headers().and_then(|headers| headers.get(name));
    if header("x-should-retry").is_some_and(|value| value == "false") {
        return None;
    }
    let Some(asked) = header("retry-after") else { return Some(wait) };
    // A date, or anything else that is not a number of seconds, may mean any time: do not guess.
    let asked = Duration::try_from_secs_f64(asked.to_str().ok()?.trim().parse().ok()?).ok()?;
    // Nobody watches a question longer than that; the error says more.
    (asked <= Duration::from_secs(30)).then(|| asked.max(wait))
}

const CLEARED: &str = "[This result was cleared to keep the conversation short. Make the same call again to see it.]";

/// Replaces every tool result with `CLEARED`. On Anthropic it also drops every thinking
/// block: Claude binds each block to everything sent before it, so after an edit the later
/// blocks are rejected (a 400 on claude-haiku-5-5 with the check on, 2026-11-21), and blocks
/// can only be removed from the front, so all go. Other protocols keep their reasoning.
fn trim(request: &mut ChatRequest, protocol: &str) {
    let anthropic = protocol == "anthropic";
    for message in &mut request.messages {
        let parts = std::mem::take(&mut message.content).into_parts();
        let kept: Vec<ContentPart> = parts
            .into_iter()
            .filter_map(|part| match part {
                ContentPart::ToolResponse(mut response) => {
                    response.content = CLEARED.to_string();
                    Some(ContentPart::ToolResponse(response))
                }
                ContentPart::ReasoningContent(_) | ContentPart::ThoughtSignature(_) if anthropic => None,
                ContentPart::Custom(custom)
                    if anthropic
                        && matches!(custom.data.get("type").and_then(Value::as_str), Some("thinking" | "redacted_thinking")) =>
                {
                    None
                }
                ContentPart::ToolCall(mut call) if anthropic => {
                    call.thought_signatures = None;
                    Some(ContentPart::ToolCall(call))
                }
                other => Some(other),
            })
            .collect();
        message.content = kept.into();
    }
}

async fn list_models(out: Out, id: String, config: Config) {
    let provider = ProviderConfig::from_endpoint(Endpoint::from_owned(endpoint(&config)))
        .with_auth(AuthData::from_single(config.api_key.clone()));
    let models = async { Client::new()?.all_model_names(adapter_kind(&config), provider).await }.await;
    match models {
        Ok(mut models) => {
            models.sort();
            models.dedup();
            send(&out, &id, 0, json!({"type": "models", "models": models}));
        }
        Err(error) => send(&out, &id, 0, json!({"type": "error", "message": error.to_string()})),
    }
}

/// A round left half done (cancelled while Cairn ran the tools, or aborted/failed
/// before the assistant answered) would leave dangling tool calls or consecutive
/// user turns, which providers reject on the next ask.
fn drop_unanswered_tail(request: &mut ChatRequest) {
    while let Some(last) = request.messages.last() {
        let is_unanswered_tool_call =
            matches!(last.role, ChatRole::Assistant) && !last.content.tool_calls().is_empty();
        let is_unanswered_user = matches!(last.role, ChatRole::User);
        if is_unanswered_tool_call || is_unanswered_user {
            request.messages.pop();
        } else {
            break;
        }
    }
}

/// Returns whether the calling task was still the conversation's running round.
async fn rollback_failed_round(conversations: &Conversations, id: &str) -> bool {
    let mut map = conversations.lock().await;
    let Some(conversation) = owned_by_this_round(&mut map, id) else { return false };
    conversation.round = None;
    drop_unanswered_tail(&mut conversation.request);
    true
}

fn matches_pending_tool_calls(request: &ChatRequest, results: &[ToolResult]) -> bool {
    let Some(last) = request.messages.last() else { return false };
    if !matches!(last.role, ChatRole::Assistant) {
        return false;
    }
    let pending: std::collections::HashSet<&str> =
        last.content.tool_calls().into_iter().map(|c| c.call_id.as_str()).collect();
    if pending.is_empty() || results.len() != pending.len() {
        return false;
    }
    let provided: std::collections::HashSet<&str> =
        results.iter().map(|r| r.call_id.as_str()).collect();
    provided == pending
}

async fn handle(line: &str, conversations: &Conversations, out: &Out) {
    let request: Request = match serde_json::from_str(line) {
        Ok(request) => request,
        Err(error) => return send(out, "", 0, json!({"type": "error", "message": format!("bad request: {error}")})),
    };
    let mut map = conversations.lock().await;
    let (id, round) = match request {
        Request::Ask { conversation, config, system, tools, text, round, trim_above, resend } => {
            let entry = map.entry(conversation.clone()).or_insert_with(|| {
                let tools = tools
                    .into_iter()
                    .map(|t| Tool::new(t.name).with_description(t.description).with_schema(t.schema))
                    .collect::<Vec<_>>();
                let mut request = ChatRequest::default().with_tools(tools);
                if !system.is_empty() {
                    request = request.with_system(system);
                }
                Conversation { config: config.clone(), request, round: None, last_input: 0, resend }
            });
            if let Some(round) = entry.round.take() {
                round.abort();
            }
            entry.config = config;
            entry.resend = resend;
            drop_unanswered_tail(&mut entry.request);
            if trim_above.is_some_and(|limit| entry.last_input > limit) {
                trim(&mut entry.request, &entry.config.protocol);
                entry.last_input = 0;
            }
            entry.request.messages.push(ChatMessage::user(text));
            (conversation, round)
        }
        Request::ToolResults { conversation, results, round } => {
            let Some(entry) = map.get_mut(&conversation) else {
                return send(out, &conversation, round, json!({"type": "error", "message": "unknown conversation"}));
            };
            if entry.round.is_some() || !matches_pending_tool_calls(&entry.request, &results) {
                return send(
                    out,
                    &conversation,
                    round,
                    json!({"type": "error", "message": "no matching pending tool calls"}),
                );
            }
            let responses: Vec<ToolResponse> =
                results.into_iter().map(|r| ToolResponse::new(r.call_id, r.content)).collect();
            // Parallel calls' results must travel as one message (Anthropic rejects them split).
            entry.request.messages.push(ChatMessage::from(responses));
            (conversation, round)
        }
        Request::Cancel { conversation } => {
            if let Some(entry) = map.get_mut(&conversation) {
                if let Some(round) = entry.round.take() {
                    round.abort();
                }
                drop_unanswered_tail(&mut entry.request);
            }
            return;
        }
        Request::Close { conversation } => {
            if let Some(round) = map.remove(&conversation).and_then(|c| c.round) {
                round.abort();
            }
            return;
        }
        Request::ListModels { conversation, config } => {
            tokio::spawn(list_models(out.clone(), conversation, config));
            return;
        }
    };
    let task = tokio::spawn(run_round(conversations.clone(), out.clone(), id.clone(), round));
    if let Some(entry) = map.get_mut(&id) {
        entry.round = Some(task);
    }
}

#[tokio::main]
async fn main() {
    if std::env::args().nth(1).as_deref() == Some("script") {
        return script::run();
    }
    let (out, mut outgoing) = mpsc::unbounded_channel::<Option<Value>>();
    let writer = tokio::spawn(async move {
        let mut stdout = tokio::io::stdout();
        while let Some(Some(event)) = outgoing.recv().await {
            let mut line = event.to_string();
            line.push('\n');
            if stdout.write_all(line.as_bytes()).await.is_err() || stdout.flush().await.is_err() {
                break;
            }
        }
    });
    let conversations: Conversations = Arc::default();
    let mut lines = BufReader::new(tokio::io::stdin()).lines();
    // Cairn closing stdin (or quitting) ends the helper.
    while let Ok(Some(line)) = lines.next_line().await {
        if !line.trim().is_empty() {
            handle(&line, &conversations, &out).await;
        }
    }
    // Flush the events already queued, even if a pending provider request
    // still owns a sender. Returning from main then stops those requests.
    let _ = out.send(None);
    let _ = writer.await;
}

#[cfg(test)]
mod retry_trace;

#[cfg(test)]
mod tests {
    use super::*;
    use genai::chat::ToolCall;

    fn assistant_with_call(call_id: &str) -> ChatMessage {
        ChatMessage::from(vec![ToolCall {
            call_id: call_id.to_string(),
            fn_name: "read_file".to_string(),
            fn_arguments: json!({"path": "a.txt"}),
            thought_signatures: None,
        }])
    }

    #[test]
    fn drop_unanswered_tail_prevents_consecutive_user_turns_and_dangling_tool_calls() {
        let mut req = ChatRequest::default();
        req.messages.push(ChatMessage::user("completed question"));
        req.messages.push(ChatMessage::assistant("completed answer"));
        req.messages.push(ChatMessage::user("cancelled question"));
        req.messages.push(assistant_with_call("call-1"));

        drop_unanswered_tail(&mut req);

        assert_eq!(req.messages.len(), 2);
        assert!(matches!(req.messages[0].role, ChatRole::User));
        assert!(matches!(req.messages[1].role, ChatRole::Assistant));
    }

    #[test]
    fn matches_pending_tool_calls_rejects_orphan_mismatched_and_partial_results() {
        let mut req = ChatRequest::default();
        req.messages.push(ChatMessage::user("q"));
        assert!(!matches_pending_tool_calls(
            &req,
            &[ToolResult { call_id: "c1".into(), content: "ok".into() }],
        ));

        req.messages.push(assistant_with_call("c1"));
        assert!(matches_pending_tool_calls(
            &req,
            &[ToolResult { call_id: "c1".into(), content: "ok".into() }],
        ));
        assert!(!matches_pending_tool_calls(
            &req,
            &[ToolResult { call_id: "wrong".into(), content: "ok".into() }],
        ));
        assert!(!matches_pending_tool_calls(&req, &[]));
    }

    #[tokio::test]
    async fn handle_rejects_orphan_tool_results_without_mutating_history() {
        let conversations: Conversations = Arc::default();
        let (out, mut rx) = mpsc::unbounded_channel();
        {
            let mut map = conversations.lock().await;
            let mut req = ChatRequest::default();
            req.messages.push(ChatMessage::user("hello"));
            req.messages.push(ChatMessage::assistant("hi"));
            map.insert(
                "conv-1".to_string(),
                Conversation {
                    config: Config {
                        protocol: "openai".into(),
                        base_url: "http://127.0.0.1:1".into(),
                        model: "m".into(),
                        api_key: "k".into(),
                    },
                    request: req,
                    round: None,
                    last_input: 0,
                    resend: false,
                },
            );
        }

        let line = json!({
            "type": "tool_results",
            "conversation": "conv-1",
            "round": 2,
            "results": [{"call_id": "orphan-1", "content": "data"}],
        })
        .to_string();
        handle(&line, &conversations, &out).await;

        let event = rx.recv().await.flatten().expect("error event expected");
        assert_eq!(event["type"], "error");
        let map = conversations.lock().await;
        let conv = map.get("conv-1").unwrap();
        assert_eq!(conv.request.messages.len(), 2);
        assert!(conv.round.is_none());
    }

    #[tokio::test]
    async fn handle_cancel_drops_unanswered_tail() {
        let conversations: Conversations = Arc::default();
        let (out, _rx) = mpsc::unbounded_channel();
        {
            let mut map = conversations.lock().await;
            let mut req = ChatRequest::default();
            req.messages.push(ChatMessage::user("q1"));
            req.messages.push(ChatMessage::assistant("a1"));
            req.messages.push(ChatMessage::user("q2"));
            req.messages.push(assistant_with_call("call-2"));
            map.insert(
                "conv-2".to_string(),
                Conversation {
                    config: Config {
                        protocol: "anthropic".into(),
                        base_url: "http://127.0.0.1:1".into(),
                        model: "m".into(),
                        api_key: "k".into(),
                    },
                    request: req,
                    round: None,
                    last_input: 0,
                    resend: false,
                },
            );
        }

        let line = json!({"type": "cancel", "conversation": "conv-2"}).to_string();
        handle(&line, &conversations, &out).await;

        let map = conversations.lock().await;
        let conv = map.get("conv-2").unwrap();
        assert_eq!(conv.request.messages.len(), 2);
        assert!(matches!(conv.request.messages[1].role, ChatRole::Assistant));
    }

    /// Asks twice while the first round's abort has not landed (tokio stops a task only when it
    /// next yields), then lets the provider answer the first round with `response`.
    /// Returns the history and whether the second round is still the running one.
    async fn history_after_late_first_round(response: &'static str) -> (Vec<ChatMessage>, bool) {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base_url = format!("http://{}/v1", listener.local_addr().unwrap());
        let conversations: Conversations = Arc::default();
        let (out, mut rx) = mpsc::unbounded_channel();
        let ask = |round: u64, text: &str| {
            json!({
                "type": "ask", "conversation": "c", "round": round, "text": text, "resend": true,
                "config": {"protocol": "openai", "base_url": base_url, "model": "m", "api_key": "k"},
            })
            .to_string()
        };

        handle(&ask(1, "first"), &conversations, &out).await;
        let (mut first_socket, _) = listener.accept().await.unwrap();
        // Taking the handle keeps the second ask's abort from reaching the first round.
        let first = conversations.lock().await.get_mut("c").unwrap().round.take().unwrap();
        handle(&ask(2, "second"), &conversations, &out).await;
        // The second round is waiting for its answer when the first one's arrives.
        let (_second_socket, _) = listener.accept().await.unwrap();
        first_socket.write_all(response.as_bytes()).await.unwrap();
        drop(first_socket);
        tokio::time::timeout(std::time::Duration::from_secs(10), first).await.expect("first round ends").unwrap();

        while let Ok(Some(event)) = rx.try_recv() {
            assert!(matches!(event["type"].as_str(), Some("text")), "a replaced round reported its end: {event}");
        }
        let another = tokio::time::timeout(Duration::from_millis(20), listener.accept()).await;
        assert!(another.is_err(), "a replaced round sent another request");
        let map = conversations.lock().await;
        let conversation = map.get("c").unwrap();
        assert_eq!(conversation.last_input, 0);
        (conversation.request.messages.clone(), conversation.round.is_some())
    }

    fn assert_only_second_question((messages, second_is_running): (Vec<ChatMessage>, bool)) {
        assert_eq!(messages.len(), 1, "{messages:?}");
        assert!(matches!(messages[0].role, ChatRole::User));
        assert_eq!(messages[0].content.first_text(), Some("second"));
        assert!(second_is_running, "the second round can no longer be cancelled");
    }

    #[tokio::test]
    async fn a_superseded_round_does_not_record_its_answer() {
        assert_only_second_question(
            history_after_late_first_round(concat!(
                "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n",
                "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"stale\"}}]}\n\n",
                "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n",
                "data: [DONE]\n\n",
            ))
            .await,
        );
    }

    #[tokio::test]
    async fn a_superseded_round_that_was_cut_off_reports_nothing() {
        assert_only_second_question(
            history_after_late_first_round(concat!(
                "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n",
                "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"stale\"}}]}\n\n",
                "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"length\"}],",
                "\"usage\":{\"prompt_tokens\":900,\"completion_tokens\":50}}\n\n",
                "data: [DONE]\n\n",
            ))
            .await,
        );
    }

    #[tokio::test]
    async fn a_superseded_round_that_fails_does_not_drop_the_new_question() {
        assert_only_second_question(
            history_after_late_first_round(
                "HTTP/1.1 500 Internal Server Error\r\ncontent-length: 0\r\nconnection: close\r\n\r\n",
            )
            .await,
        );
    }

    /// Reads one HTTP request from `listener`, answers it with `response` and returns its JSON body.
    async fn serve(listener: &tokio::net::TcpListener, response: &str) -> Value {
        use tokio::io::AsyncReadExt;
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut received = Vec::new();
        let body = loop {
            let mut chunk = [0; 4096];
            let count = socket.read(&mut chunk).await.unwrap();
            assert!(count > 0, "the request ended early");
            received.extend_from_slice(&chunk[..count]);
            let text = String::from_utf8_lossy(&received);
            let Some((head, body)) = text.split_once("\r\n\r\n") else { continue };
            let length = head
                .lines()
                .find_map(|line| line.to_lowercase().strip_prefix("content-length:")?.trim().parse::<usize>().ok())
                .unwrap();
            if body.len() >= length {
                break serde_json::from_str(body).unwrap();
            }
        };
        socket.write_all(response.as_bytes()).await.unwrap();
        body
    }

    /// `serve` with a stream of `events`, in the framing of the protocol they belong to.
    async fn serve_round(listener: &tokio::net::TcpListener, events: &[Value]) -> Value {
        let mut response =
            "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n".to_string();
        for event in events {
            match event["type"].as_str() {
                Some(name) => response += &format!("event: {name}\ndata: {event}\n\n"),
                None => response += &format!("data: {event}\n\n"),
            }
        }
        if events.iter().all(|event| event["type"].is_null()) {
            response += "data: [DONE]\n\n";
        }
        serve(listener, &response).await
    }

    fn ask(listener: &tokio::net::TcpListener, protocol: &str, round: u64) -> String {
        json!({
            "type": "ask", "conversation": "c", "round": round, "text": "q", "resend": true,
            "config": {"protocol": protocol, "base_url": format!("http://{}", listener.local_addr().unwrap()),
                       "model": "m", "api_key": "k"},
        })
        .to_string()
    }

    /// The next event that ends a round.
    async fn round_end(rx: &mut mpsc::UnboundedReceiver<Option<Value>>) -> Value {
        loop {
            let event = tokio::time::timeout(std::time::Duration::from_secs(10), rx.recv()).await;
            let event = event.expect("the round ends").flatten().unwrap();
            if !matches!(event["type"].as_str(), Some("text" | "reasoning")) {
                return event;
            }
        }
    }

    fn assert_cut_off(event: &Value, [input, cached, output]: [i32; 3]) {
        assert_eq!(event["type"], "error", "{event}");
        assert_eq!(event["message"], "the model's reply was cut off at the output limit");
        assert_eq!(
            [&event["input_tokens"], &event["cached_tokens"], &event["output_tokens"]],
            [&json!(input), &json!(cached), &json!(output)],
            "{event}"
        );
    }

    /// An Anthropic reply cut off inside a tool call: the block never stops.
    fn cut_off_tool_call() -> [Value; 5] {
        [
            json!({"type": "message_start", "message": {
                "id": "m", "type": "message", "role": "assistant", "model": "m", "content": [],
                "usage": {"input_tokens": 10, "cache_creation_input_tokens": 200, "cache_read_input_tokens": 3000,
                          "output_tokens": 1}}}),
            json!({"type": "content_block_start", "index": 0,
                   "content_block": {"type": "tool_use", "id": "t1", "name": "read", "input": {}}}),
            json!({"type": "content_block_delta", "index": 0,
                   "delta": {"type": "input_json_delta", "partial_json": "{\"path\":"}}),
            json!({"type": "message_delta", "delta": {"stop_reason": "max_tokens"}, "usage": {"output_tokens": 32000}}),
            json!({"type": "message_stop"}),
        ]
    }

    #[tokio::test]
    async fn a_cut_off_tool_call_does_not_run_but_reports_what_it_used() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let conversations: Conversations = Arc::default();
        let (out, mut rx) = mpsc::unbounded_channel();
        handle(&ask(&listener, "anthropic", 1), &conversations, &out).await;
        serve_round(&listener, &cut_off_tool_call()).await;
        assert_cut_off(&round_end(&mut rx).await, [3210, 3000, 32000]);
        let map = conversations.lock().await;
        assert!(map["c"].request.messages.is_empty());
        assert_eq!(map["c"].last_input, 3210);
    }

    /// OpenAI sends the usage after the finish reason, in a chunk of its own; some compatible
    /// servers send none.
    #[tokio::test]
    async fn a_cut_off_answer_reports_what_it_used() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let conversations: Conversations = Arc::default();
        let (out, mut rx) = mpsc::unbounded_channel();
        let answer = [
            json!({"choices": [{"index": 0, "delta": {"content": "half an ans"}}]}),
            json!({"choices": [{"index": 0, "delta": {}, "finish_reason": "length"}]}),
            json!({"choices": [], "usage": {"prompt_tokens": 900, "completion_tokens": 50,
                                             "prompt_tokens_details": {"cached_tokens": 640}}}),
        ];
        handle(&ask(&listener, "openai", 1), &conversations, &out).await;
        serve_round(&listener, &answer).await;
        assert_cut_off(&round_end(&mut rx).await, [900, 640, 50]);
        assert_eq!(conversations.lock().await["c"].request.messages.len(), 2);

        handle(&ask(&listener, "openai", 2), &conversations, &out).await;
        serve_round(&listener, &answer[..2]).await;
        assert_cut_off(&round_end(&mut rx).await, [0, 0, 0]);
    }

    /// `client` reaches the Responses API only at OpenAI's own address.
    fn responses_client(listener: &tokio::net::TcpListener) -> Client {
        let url = format!("http://{}/v1/", listener.local_addr().unwrap());
        let resolver = ServiceTargetResolver::from_resolver_fn(
            move |target: ServiceTarget| -> Result<ServiceTarget, genai::resolver::Error> {
                Ok(ServiceTarget {
                    endpoint: Endpoint::from_owned(url.clone()),
                    auth: AuthData::from_single("k"),
                    model: ModelIden::new(AdapterKind::OpenAIResp, target.model.model_name),
                })
            },
        );
        Client::builder().with_service_target_resolver(resolver).build().unwrap()
    }

    /// What a round fails with when the service answers `response`.
    async fn failure(client: &Client, listener: &tokio::net::TcpListener, response: &str) -> genai::Error {
        let reply = client.exec_chat_stream("m", ChatRequest::from_user("q"), None).await.unwrap();
        let (end, _) = tokio::join!(forward(reply, |_| {}), serve(listener, response));
        end.unwrap_err()
    }

    /// The Responses API ends a reply with an event of its own. A connection that closes before it
    /// leaves half an answer, which must not pass for a whole one.
    #[tokio::test]
    async fn a_responses_stream_without_its_final_event_is_not_an_answer() {
        let text = json!({"type": "response.output_text.delta", "output_index": 0, "content_index": 0, "delta": "half"});
        let ended = |status: &str, details: Value| {
            json!({"type": format!("response.{status}"), "response": {
                "id": "r", "status": status, "model": "m", "output": [], "incomplete_details": details,
                "usage": {"input_tokens": 9, "output_tokens": 1, "total_tokens": 10}}})
        };
        for (last, is_final) in [
            (None, false),
            (Some(ended("completed", Value::Null)), true),
            (Some(ended("incomplete", json!({"reason": "max_output_tokens"}))), true),
        ] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let client = responses_client(&listener);
            let events: Vec<Value> = std::iter::once(text.clone()).chain(last).collect();
            let response = client.exec_chat_stream("m", ChatRequest::from_user("q"), None).await.unwrap();
            let sent = std::sync::Mutex::new(vec![]);
            // The request goes out when the stream is first read.
            let round = async {
                tokio::join!(
                    forward(response, |event| sent.lock().unwrap().push(event)),
                    serve_round(&listener, &events)
                )
            };
            let (end, _) =
                tokio::time::timeout(std::time::Duration::from_secs(10), round).await.expect("the round ends");
            assert_eq!(end.unwrap().is_some(), is_final, "{events:?}");
            assert_eq!(sent.into_inner().unwrap(), [json!({"type": "text", "delta": "half"})]);
        }
    }

    /// The provider does not bill a request it rejects as too long, so only the second one counts;
    /// it is sent once more, and a cut-off reply is not a reason to send it again.
    #[tokio::test]
    async fn a_round_retried_as_too_long_and_then_cut_off_is_counted_once() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let conversations: Conversations = Arc::default();
        let (out, mut rx) = mpsc::unbounded_channel();
        handle(&ask(&listener, "anthropic", 1), &conversations, &out).await;
        let body = r#"{"type":"error","error":{"type":"invalid_request_error","message":"prompt is too long"}}"#;
        let rejection = format!(
            "HTTP/1.1 400 Bad Request\r\ncontent-type: application/json\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}",
            body.len()
        );
        serve(&listener, &rejection).await;
        serve_round(&listener, &cut_off_tool_call()).await;
        assert_cut_off(&round_end(&mut rx).await, [3210, 3000, 32000]);
        assert!(conversations.lock().await["c"].round.is_none(), "the cut-off round is still running");
        assert!(rx.try_recv().is_err());
    }

    fn answer_with(status: &str, body: &str) -> String {
        format!("HTTP/1.1 {status}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}", body.len())
    }

    /// A service that is down for a moment costs a wait, not the question: the same round, with what
    /// the tools returned, is sent again, twice at most.
    #[tokio::test]
    async fn a_round_the_service_could_not_take_is_sent_again() {
        let calls = json!({"choices": [{"index": 0, "finish_reason": "tool_calls", "delta": {"tool_calls": [
            {"index": 0, "id": "t1", "type": "function", "function": {"name": "read", "arguments": "{}"}}]}}]});
        let answer = json!({"choices": [{"index": 0, "delta": {"content": "found"}, "finish_reason": "stop"}]});
        for down in [2, 3] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let conversations: Conversations = Arc::default();
            let (out, mut rx) = mpsc::unbounded_channel();
            handle(&ask(&listener, "openai", 1), &conversations, &out).await;
            serve_round(&listener, std::slice::from_ref(&calls)).await;
            assert_eq!(round_end(&mut rx).await["type"], "tool_calls");
            let results = json!({"type": "tool_results", "conversation": "c", "round": 2,
                                 "results": [{"call_id": "t1", "content": "looked up"}]});
            handle(&results.to_string(), &conversations, &out).await;

            let mut sent = vec![];
            for _ in 0..down {
                sent.push(serve(&listener, &answer_with("503 Service Unavailable", "")).await);
            }
            if down == 2 {
                sent.push(serve_round(&listener, std::slice::from_ref(&answer)).await);
            }
            let end = round_end(&mut rx).await;
            assert!(sent[0].to_string().contains("looked up"));
            assert!(sent.iter().all(|body| *body == sent[0]), "{sent:?}");
            // The question, the call, its result and the answer, if there was one. What was looked up
            // stays for the next question either way.
            let map = conversations.lock().await;
            assert!(map["c"].round.is_none());
            if down == 2 {
                assert_eq!((&end["type"], map["c"].request.messages.len()), (&json!("done"), 4), "{end}");
            } else {
                assert!(end["message"].as_str().unwrap().contains("503"), "{end}");
                assert_eq!(map["c"].request.messages.len(), 3);
            }
        }
    }

    /// Another refusal would come again, and the service may say when, or not, to come back.
    #[tokio::test]
    async fn only_a_passing_failure_of_the_service_is_worth_a_wait() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        for (status, wait) in [
            ("503 Service Unavailable", Some(8)),
            ("500 Internal Server Error", Some(8)),
            ("529 Overloaded\r\nretry-after: 1.5", Some(8)),
            ("503 Service Unavailable\r\nretry-after: 20", Some(20)),
            ("503 Service Unavailable\r\nretry-after: 3600", None),
            ("503 Service Unavailable\r\nretry-after: 99999999999999999999999", None),
            ("503 Service Unavailable\r\nretry-after: Sat, 26 Dec 2026 16:00:00 GMT", None),
            ("503 Service Unavailable\r\nretry-after: -1", None),
            ("503 Service Unavailable\r\nx-should-retry: false", None),
            ("429 Too Many Requests\r\nretry-after: 1", None),
            ("401 Unauthorized", None),
        ] {
            let error = failure(&responses_client(&listener), &listener, &answer_with(status, "")).await;
            assert_eq!(resend_wait(&error, Duration::from_secs(8)), wait.map(Duration::from_secs), "{status}: {error}");
        }
    }

    /// A question is cut down and sent again only when it was too long, not whenever an error says so.
    #[tokio::test]
    async fn the_words_of_an_error_do_not_overrule_its_status() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let client = responses_client(&listener);
        for (status, expected) in [
            ("400 Bad Request", true),
            ("413 Payload Too Large", true),
            ("422 Unprocessable Entity", true),
            ("401 Unauthorized", false),
            ("429 Too Many Requests", false),
            ("503 Service Unavailable", false),
        ] {
            let response = answer_with(status, "context length exceeded");
            assert_eq!(too_long(&failure(&client, &listener, &response).await), expected, "{status}");
        }
        // A stream has said 200 by then.
        let failed = json!({"type": "response.failed", "response": {"id": "r", "status": "failed", "model": "m",
            "output": [], "error": {"code": "context_length_exceeded", "message": "context length exceeded"}}});
        let stream = format!("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n\
                              event: response.failed\ndata: {failed}\n\n");
        assert!(too_long(&failure(&client, &listener, &stream).await));
    }

    /// The history keeps a reply once, so what the reader saw of it must not come a second time.
    /// Until something is shown, a question that was too long is cut down and sent again.
    #[tokio::test]
    async fn a_round_that_has_shown_something_is_not_sent_again() {
        let start = json!({"type": "message_start", "message": {"id": "m", "type": "message", "role": "assistant",
            "model": "m", "content": [], "usage": {"input_tokens": 1, "output_tokens": 1}}});
        let delta = |delta: Value| json!({"type": "content_block_delta", "index": 0, "delta": delta});
        let block = |kind: &str| {
            json!({"type": "content_block_start", "index": 0, "content_block": {"type": kind, "text": "", "thinking": ""}})
        };
        let text = [block("text"), delta(json!({"type": "text_delta", "text": "half"}))];
        let thinking = [block("thinking"), delta(json!({"type": "thinking_delta", "thinking": "hm"}))];
        let too_long =
            json!({"type": "error", "error": {"type": "invalid_request_error", "message": "prompt is too long"}});
        for (before, shown) in [(&text[..], Some("text")), (&thinking[..], Some("reasoning")), (&[], None)] {
            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let conversations: Conversations = Arc::default();
            let (out, mut rx) = mpsc::unbounded_channel();
            handle(&ask(&listener, "anthropic", 1), &conversations, &out).await;
            let events: Vec<Value> =
                [&[start.clone()], before, std::slice::from_ref(&too_long)].concat();
            serve_round(&listener, &events).await;
            if shown.is_none() {
                serve_round(&listener, &[start.clone(), text[0].clone(), text[1].clone(),
                    json!({"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 1}}),
                    json!({"type": "message_stop"})]).await;
            }
            let mut types = vec![];
            while !matches!(types.last().map(String::as_str), Some("error" | "done")) {
                let event = tokio::time::timeout(Duration::from_secs(10), rx.recv()).await;
                let event = event.expect("the round ends").flatten().unwrap();
                types.push(event["type"].as_str().unwrap().to_string());
            }
            assert_eq!(types, shown.map_or(["text", "done"], |shown| [shown, "error"]));
        }
    }

    /// Topic guides that start over by themselves do not ask for it.
    #[tokio::test]
    async fn a_question_that_does_not_ask_for_it_is_sent_once() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let conversations: Conversations = Arc::default();
        let (out, mut rx) = mpsc::unbounded_channel();
        let mut ask: Value = serde_json::from_str(&ask(&listener, "openai", 1)).unwrap();
        ask["resend"] = json!(false);
        handle(&ask.to_string(), &conversations, &out).await;
        serve(&listener, &answer_with("503 Service Unavailable", "")).await;
        assert_eq!(round_end(&mut rx).await["type"], "error");
    }

    #[tokio::test]
    async fn an_anthropic_round_caches_its_prefix_and_reports_what_it_used() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let conversations: Conversations = Arc::default();
        let (out, mut rx) = mpsc::unbounded_channel();
        let round = [
            json!({"type": "message_start", "message": {
                "id": "m", "type": "message", "role": "assistant", "model": "m", "content": [],
                "usage": {"input_tokens": 10, "cache_creation_input_tokens": 200, "cache_read_input_tokens": 3000,
                          "output_tokens": 1}}}),
            json!({"type": "content_block_start", "index": 0,
                   "content_block": {"type": "tool_use", "id": "t1", "name": "read", "input": {}}}),
            json!({"type": "content_block_delta", "index": 0,
                   "delta": {"type": "input_json_delta", "partial_json": "{\"path\":\"a\"}"}}),
            json!({"type": "content_block_stop", "index": 0}),
            json!({"type": "message_delta", "delta": {"stop_reason": "tool_use"}, "usage": {"output_tokens": 7}}),
            json!({"type": "message_stop"}),
        ];
        let ask = json!({
            "type": "ask", "conversation": "c", "round": 1, "text": "q", "system": "s",
            "config": {"protocol": "anthropic", "base_url": format!("http://{}", listener.local_addr().unwrap()),
                       "model": "m", "api_key": "k"},
            "tools": [{"name": "read", "description": "d", "schema": {"type": "object"}}],
        });
        handle(&ask.to_string(), &conversations, &out).await;
        serve_round(&listener, &round).await;
        let event = rx.recv().await.flatten().unwrap();
        assert_eq!(event["type"], "tool_calls", "{event}");
        assert_eq!(
            [&event["input_tokens"], &event["cached_tokens"], &event["output_tokens"]],
            [&json!(3210), &json!(3000), &json!(7)]
        );

        let results =
            json!({"type": "tool_results", "conversation": "c", "round": 2, "results": [{"call_id": "t1", "content": "x"}]});
        handle(&results.to_string(), &conversations, &out).await;
        let body = serve_round(&listener, &round).await;
        // The question and its results: the last two messages Cairn sent, never the model's own.
        let marked: Vec<bool> = body["messages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["content"].as_array().is_some_and(|parts| parts.last().unwrap()["cache_control"].is_object()))
            .collect();
        assert_eq!(marked, [true, false, true], "{body}");
        rx.recv().await.flatten().unwrap();
        let map = conversations.lock().await;
        assert!(map["c"].request.messages.iter().all(|m| m.options.is_none()));
    }

    #[test]
    fn openai_keys_use_the_responses_api_and_other_services_chat_completions() {
        let kind = |protocol: &str, base: &str| {
            adapter_kind(&Config {
                protocol: protocol.into(),
                base_url: base.into(),
                model: "m".into(),
                api_key: "k".into(),
            })
        };
        assert_eq!(kind("openai", " https://api.openai.com/v1/ "), AdapterKind::OpenAIResp);
        assert_eq!(kind("chatgpt", ""), AdapterKind::OpenAIResp);
        assert_eq!(kind("openai", "https://api.deepseek.com"), AdapterKind::OpenAI);
        assert_eq!(kind("openai", "https://api.openai.com.example.org/v1"), AdapterKind::OpenAI);
        assert_eq!(kind("anthropic", "https://api.anthropic.com"), AdapterKind::Anthropic);
    }

    #[test]
    fn only_the_chatgpt_plan_gets_a_session_header() {
        let session = |protocol: &str| {
            let config = json!({"protocol": protocol, "base_url": "", "model": "m", "api_key": "k"});
            let options = chat_options(&serde_json::from_value(config).unwrap(), "c");
            options.extra_headers.map(|h| h.iter().map(|(k, v)| (k.clone(), v.clone())).collect::<Vec<_>>())
        };
        assert_eq!(session("chatgpt"), Some(vec![("session_id".to_string(), "c".to_string())]));
        assert_eq!(session("openai"), None);
        assert_eq!(session("anthropic"), None);
    }
}
