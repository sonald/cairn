//! Asks, sends tool results, cancels and closes at random moments while the service answers late,
//! fails in every way or stops halfway, and writes down what happened. After the tests,
//! scripts/check-traces.py asks TLC whether the model in specs/tla/AIRetry.tla allows each
//! recorded run.

use super::*;
use std::io::Write;
use std::sync::atomic::{AtomicU64, Ordering};
use tokio::io::AsyncReadExt;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Notify;

/// splitmix64: the same choices for the same seed.
struct Random(AtomicU64);

impl Random {
    fn below(&self, limit: u64) -> u64 {
        const STEP: u64 = 0x9E37_79B9_7F4A_7C15;
        let mut z = self.0.fetch_add(STEP, Ordering::Relaxed).wrapping_add(STEP);
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        (z ^ (z >> 31)) % limit
    }

    async fn dawdle(&self) {
        if self.below(3) > 0 {
            tokio::time::sleep(Duration::from_micros(self.below(3_000))).await;
        }
    }
}

/// The lines in the order they are written, whichever task writes them.
struct Trace(std::sync::Mutex<std::fs::File>);

impl Trace {
    fn new(name: &str) -> Self {
        // Every run writes the same files.
        let directory = concat!(env!("CARGO_MANIFEST_DIR"), "/../../.build/retry-traces");
        std::fs::create_dir_all(directory).unwrap();
        Self(std::sync::Mutex::new(std::fs::File::create(format!("{directory}/{name}.jsonl")).unwrap()))
    }

    fn record(&self, event: Value) {
        writeln!(self.0.lock().unwrap(), "{event}").unwrap();
    }
}

/// The round a request belongs to: the last message says it, as a question or a tool's result.
/// A result that was cleared does not say it any more; no request should end with one, so it counts
/// for the `latest` round, for the model to refuse. None when the helper went away first.
async fn read_round(socket: &mut TcpStream, latest: &AtomicU64) -> Option<u64> {
    let mut received = Vec::new();
    loop {
        let mut chunk = [0; 4096];
        let count = socket.read(&mut chunk).await.ok()?;
        if count == 0 {
            return None;
        }
        received.extend_from_slice(&chunk[..count]);
        let text = String::from_utf8_lossy(&received);
        let Some((head, body)) = text.split_once("\r\n\r\n") else { continue };
        let length = head
            .lines()
            .find_map(|line| line.to_lowercase().strip_prefix("content-length:")?.trim().parse::<usize>().ok())
            .unwrap();
        if body.len() >= length {
            let body: Value = serde_json::from_str(body).unwrap();
            let content = body["messages"].as_array().unwrap().last().unwrap()["content"].as_str().unwrap().to_string();
            let said = content.strip_prefix("round ").map(|round| round.parse().unwrap());
            let round = said.unwrap_or(latest.load(Ordering::Relaxed));
            latest.store(round, Ordering::Relaxed);
            return Some(round);
        }
    }
}

async fn serve(
    mut socket: TcpStream,
    random: Arc<Random>,
    trace: Arc<Trace>,
    latest: Arc<AtomicU64>,
    hanging: Arc<AtomicU64>,
) {
    let Some(round) = read_round(&mut socket, &latest).await else { return };
    trace.record(json!({"ev": "request", "r": round}));
    random.dawdle().await;
    const STREAM: &str = "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n";
    let chunk = |delta: Value, finish: Value| {
        format!("data: {}\n\n", json!({"choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}))
    };
    let refuse = |status: &str, body: &str| {
        format!("HTTP/1.1 {status}\r\ncontent-length: {}\r\nconnection: close\r\n\r\n{body}", body.len())
    };
    let fails = |how: &str| trace.record(json!({"ev": "fail", "r": round, "how": how}));
    let choice = random.below(20);
    let response = match choice {
        0..6 => {
            fails("passing");
            refuse(["503 Service Unavailable", "500 Internal Server Error"][random.below(2) as usize], "")
        }
        6..9 => {
            fails("long");
            refuse("400 Bad Request", "context length exceeded")
        }
        9 => {
            fails("other");
            refuse("401 Unauthorized", "")
        }
        // It hangs until the round is stopped.
        10 => {
            hanging.store(round, Ordering::Relaxed);
            let _ = socket.read(&mut [0; 1]).await;
            return;
        }
        _ => {
            if choice > 12 {
                trace.record(json!({"ev": "show", "r": round}));
                let text = chunk(json!({"content": "half"}), Value::Null);
                if socket.write_all(format!("{STREAM}{text}").as_bytes()).await.is_err() {
                    return;
                }
                random.dawdle().await;
            }
            let head = if choice > 12 { "" } else { STREAM };
            let end = if choice == 18 {
                fails("long");
                format!("data: {}\n\n", json!({"error": {"message": "context length exceeded"}}))
            } else if choice == 19 {
                // The connection closes in the middle of the reply.
                fails("other");
                "data: {".to_string()
            } else if choice == 12 || choice == 16 {
                trace.record(json!({"ev": "answer", "r": round, "calls": false}));
                chunk(json!({"content": "."}), json!("stop")) + "data: [DONE]\n\n"
            } else {
                trace.record(json!({"ev": "answer", "r": round, "calls": true}));
                let call =
                    json!({"index": 0, "id": "t", "type": "function", "function": {"name": "read", "arguments": "{}"}});
                chunk(json!({"tool_calls": [call]}), json!("tool_calls")) + "data: [DONE]\n\n"
            };
            format!("{head}{end}")
        }
    };
    let _ = socket.write_all(response.as_bytes()).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 3)]
async fn a_round_may_be_stopped_anywhere() {
    for seeds in [0..10, 10..20, 20..30, 30..40, 40..50, 50..60] {
        futures::future::join_all(seeds.map(record_run)).await;
    }
}

/// Waits until every round has ended, but for one that waits for a reply that never comes, and
/// writes that down after all they said. If that takes too long, the model is to refuse it.
async fn rest(conversations: &Conversations, hanging: &AtomicU64, round: u64, out: &Out, written: &Notify) {
    let hangs = || round > 0 && hanging.load(Ordering::Relaxed) == round;
    for _ in 0..5_000 {
        // Every task that is done has let go of the conversations, also one that was stopped.
        if Arc::strong_count(conversations) <= if hangs() { 2 } else { 1 } {
            break;
        }
        tokio::time::sleep(Duration::from_millis(1)).await;
    }
    out.send(Some(json!({"ev": "rest", "hangs": hangs()}))).unwrap();
    written.notified().await;
}

async fn record_run(seed: u64) {
    let random = Arc::new(Random(AtomicU64::new(seed << 32)));
    let trace = Arc::new(Trace::new(&format!("a_round_may_be_stopped_anywhere-{seed}")));
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base_url = format!("http://{}/v1", listener.local_addr().unwrap());
    // The round that waits for a reply that never comes; 0 for none.
    let hanging = Arc::new(AtomicU64::new(0));
    let service = tokio::spawn({
        let (random, trace, hanging) = (random.clone(), trace.clone(), hanging.clone());
        async move {
            let latest = Arc::new(AtomicU64::new(0));
            while let Ok((socket, _)) = listener.accept().await {
                tokio::spawn(serve(socket, random.clone(), trace.clone(), latest.clone(), hanging.clone()));
            }
        }
    });

    let conversations: Conversations = Arc::default();
    let (out, mut events) = mpsc::unbounded_channel::<Option<Value>>();
    // The round whose calls may be answered; 0 for none.
    let lookups = Arc::new(AtomicU64::new(0));
    let written = Arc::new(Notify::new());
    let reader = tokio::spawn({
        let (trace, lookups, written) = (trace.clone(), lookups.clone(), written.clone());
        async move {
            while let Some(Some(event)) = events.recv().await {
                if event["ev"] == "rest" {
                    trace.record(event);
                    written.notify_one();
                    continue;
                }
                trace.record(json!({"ev": "told", "r": event["round"], "how": event["type"]}));
                if event["type"] == "tool_calls" {
                    lookups.store(event["round"].as_u64().unwrap(), Ordering::Relaxed);
                }
            }
        }
    });

    let mut round = 0;
    for _ in 0..12 {
        let choice = random.below(10);
        if choice < 2 && round > 0 {
            trace.record(json!({"ev": "stop"}));
            let line = json!({"type": if choice == 0 { "cancel" } else { "close" }, "conversation": "c"});
            handle(&line.to_string(), &conversations, &out).await;
            trace.record(json!({"ev": "handled"}));
        } else if round > 0 && lookups.load(Ordering::Relaxed) == round && choice < 9 {
            round += 1;
            trace.record(json!({"ev": "results", "r": round}));
            let line = json!({"type": "tool_results", "conversation": "c", "round": round,
                              "results": [{"call_id": "t", "content": format!("round {round}")}]});
            handle(&line.to_string(), &conversations, &out).await;
            trace.record(json!({"ev": "handled"}));
        } else if choice < 7 {
            round += 1;
            let resends = random.below(5) > 0;
            trace.record(json!({"ev": "ask", "r": round, "resends": resends}));
            let line = json!({
                "type": "ask", "conversation": "c", "round": round, "text": format!("round {round}"), "resend": resends,
                "config": {"protocol": "openai", "base_url": base_url, "model": "m", "api_key": "k"},
            });
            handle(&line.to_string(), &conversations, &out).await;
            trace.record(json!({"ev": "handled"}));
        }
        // Often long enough for a round to end.
        let limit = if random.below(2) == 0 { 20_000 } else { 200_000 };
        tokio::time::sleep(Duration::from_micros(random.below(limit))).await;
        if random.below(4) == 0 {
            rest(&conversations, &hanging, round, &out, &written).await;
        }
    }
    rest(&conversations, &hanging, round, &out, &written).await;

    trace.record(json!({"ev": "stop"}));
    handle(&json!({"type": "close", "conversation": "c"}).to_string(), &conversations, &out).await;
    trace.record(json!({"ev": "handled"}));
    // Every task that is done has let go of the conversations, also one that was stopped.
    let ended = async {
        while Arc::strong_count(&conversations) > 1 {
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    };
    tokio::time::timeout(Duration::from_secs(10), ended).await.expect("every round ends");
    out.send(None).unwrap();
    reader.await.unwrap();
    trace.record(json!({"ev": "idle"}));
    service.abort();
}
