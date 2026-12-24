//! `cairn-ai script`: runs one Python script the model wrote, then exits. Cairn starts a
//! process for each script, so a script that hangs or runs out of memory ends with it and
//! touches no conversation.
//!
//! The interpreter is Monty. It has no way to open files, start programs or reach the network;
//! a script can only compute, print, and call the functions Cairn names, which Cairn answers.
//!
//! In (Cairn → script), one JSON object per line:
//!   {"type":"run","code":S,"functions":[S],"limits":{"compute_ms":N,"wall_ms":N,"memory":N,"calls":N,"output":N}}
//!                                           once, first
//!   {"type":"return","id":N,"value":V}       the answer to call N
//!   {"type":"return","id":N,"error":S}       raised in the script as a ValueError
//! Out (script → Cairn):
//!   {"type":"call","id":N,"name":S,"args":[V],"kwargs":{S:V}}   the script waits for the answer
//!   {"type":"end","output":S,"cut":N,"calls":N,"error":S|null}  last; `output` is what it printed,
//!       `cut` how many characters are left out of it, `error` a Python traceback
//! Cairn closing stdin ends the script.

use monty::{MontyRun, RunProgress};
use monty_types::{
    CompileOptions, ExcType, ExtFunctionResult, MontyException, MontyObject, NameLookupResult, ObjectRef, PrintWriter,
    ResourceLimits, ResourceTracker,
};
use serde::Deserialize;
use serde_json::{Map, Value, json};
use std::io::{BufRead, Write};
use std::time::{Duration, Instant};

/// Bounds the script's memory; without a limit set, as in the long-lived helper, it only counts.
#[global_allocator]
static ALLOCATOR: monty_alloc::LimitedAllocator = monty_alloc::LimitedAllocator;

#[derive(Deserialize)]
struct Run {
    code: String,
    functions: Vec<String>,
    limits: Limits,
}

#[derive(Deserialize, Clone, Copy)]
struct Limits {
    /// Time in the interpreter itself; waiting for Cairn's answers does not count.
    compute_ms: u64,
    /// Time in all; past it no call is answered, so the script ends soon.
    wall_ms: u64,
    memory: usize,
    calls: u64,
    /// Characters of output passed on.
    output: usize,
}

/// The most a script may print before it is stopped; `Limits::output` of it are passed on.
const MAX_PRINTED: usize = 4 << 20;

pub fn run() {
    let mut lines = std::io::stdin().lock().lines();
    let Some(Ok(first)) = lines.next() else { return };
    let request: Run = match serde_json::from_str(&first) {
        Ok(request) => request,
        Err(error) => return say(&json!({"type": "end", "output": "", "cut": 0, "calls": 0, "error": error.to_string()})),
    };
    // The process may use this much and no more, whatever the interpreter counts.
    let _ = monty_alloc::set_hard_limit(monty_types::memory_limit_with_headroom(Some(request.limits.memory), false));
    let end = execute(&request, |call| {
        say(call);
        lines.next().and_then(Result::ok).and_then(|line| serde_json::from_str(&line).ok())
    });
    if let Some(end) = end {
        say(&end);
    }
}

fn say(message: &Value) {
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{message}");
    let _ = out.flush();
}

/// Runs in front of every script: models use these modules without importing them, and each
/// failure for that costs a round. One line, which `written` takes out of tracebacks again.
const IMPORTS: &str = "import re, json, math, collections, itertools, functools, datetime\n";

/// Runs the script; `answer` passes a call to Cairn and waits for the reply. Returns the `end`
/// message, or nothing when Cairn is gone.
fn execute(request: &Run, mut answer: impl FnMut(&Value) -> Option<Value>) -> Option<Value> {
    let limits = request.limits;
    let tracker = ResourceTracker::new(ResourceLimits {
        max_feed_duration: Some(Duration::from_millis(limits.compute_ms)),
        max_memory: Some(limits.memory),
        ..Default::default()
    });
    let functions = request.functions.iter().map(|name| MontyObject::function(name.clone(), None)).collect();
    let mut output = String::new();
    let mut calls = 0;
    let deadline = Instant::now() + Duration::from_millis(limits.wall_ms);
    let code = IMPORTS.to_owned() + &request.code;
    let started = MontyRun::new(code, "script.py", request.functions.clone(), CompileOptions::default());
    let mut step = started
        .and_then(|script| script.start(functions, tracker, PrintWriter::CollectString(&mut output, Some(MAX_PRINTED))));
    let error = loop {
        // Every step prints into `output`, so nothing printed before an error is lost.
        let progress = match step {
            Err(error) => break Some(written(&error)),
            Ok(progress) => progress,
        };
        let print = PrintWriter::CollectString(&mut output, Some(MAX_PRINTED));
        step = match progress {
            RunProgress::Complete(_) => break None,
            RunProgress::FunctionCall(call) => {
                let result = if !request.functions.contains(&call.function_name) {
                    ExtFunctionResult::NotFound(call.function_name.clone())
                } else if calls == limits.calls {
                    raise(ExcType::RuntimeError, format!("the script made {calls} function calls, the most it may"))
                } else if Instant::now() > deadline {
                    let seconds = limits.wall_ms / 1000;
                    raise(ExcType::TimeoutError, format!("the script ran for {seconds} s, the longest it may"))
                } else {
                    calls += 1;
                    let args: Vec<Value> = call.args.args().map(json_value).collect();
                    let kwargs: Map<String, Value> =
                        call.args.kwargs().map(|(name, value)| (key(name), json_value(value))).collect();
                    let reply = answer(&json!({
                        "type": "call", "id": calls, "name": call.function_name, "args": args, "kwargs": kwargs,
                    }))?;
                    match reply["error"].as_str() {
                        Some(message) => raise(ExcType::ValueError, message.to_owned()),
                        None => ExtFunctionResult::Return(python_value(&reply["value"])),
                    }
                };
                call.resume(result, print)
            }
            RunProgress::OsCall(call) => {
                let result = call.function_call.no_handler_result();
                call.resume(result, print)
            }
            RunProgress::NameLookup(lookup) => lookup.resume(NameLookupResult::Undefined, print),
            RunProgress::ResolveFutures(_) => break Some("nothing here can be awaited; call the functions directly".into()),
        };
    };
    let total = output.chars().count();
    let shown: String = output.chars().take(limits.output).collect();
    Some(json!({
        "type": "end", "output": shown, "cut": total.saturating_sub(limits.output), "calls": calls, "error": error,
    }))
}

/// The error with the line numbers of the script as the model wrote it.
fn written(error: &MontyException) -> String {
    let mut frames = error.traceback().to_vec();
    for frame in &mut frames {
        frame.start.line = frame.start.line.saturating_sub(1);
        frame.end.line = frame.end.line.saturating_sub(1);
    }
    MontyException::with_traceback(error.exc_type(), error.message().map(str::to_owned), frames).to_string()
}

fn raise(kind: ExcType, message: String) -> ExtFunctionResult {
    ExtFunctionResult::Error(MontyException::new(kind, Some(message)))
}

fn python_value(value: &Value) -> MontyObject {
    match value {
        Value::Null => MontyObject::none(),
        Value::Bool(value) => MontyObject::bool(*value),
        Value::Number(value) => match value.as_i64() {
            Some(value) => MontyObject::int(value),
            None => MontyObject::float(value.as_f64().unwrap_or(f64::NAN)),
        },
        Value::String(value) => MontyObject::string(value.clone()),
        Value::Array(items) => MontyObject::list(items.iter().map(python_value)),
        Value::Object(pairs) => {
            MontyObject::dict(pairs.iter().map(|(name, value)| (MontyObject::string(name.clone()), python_value(value))))
        }
    }
}

/// An argument as JSON; what JSON has no form for goes as its `repr`, which Cairn's checks refuse
/// where it matters.
fn json_value(value: ObjectRef<'_>) -> Value {
    if let Some(value) = value.as_bool() {
        json!(value)
    } else if let Some(value) = value.as_int() {
        json!(value)
    } else if let Some(value) = value.as_float() {
        json!(value)
    } else if let Some(value) = value.as_str() {
        json!(value)
    } else if let Some(items) = value.items() {
        items.into_iter().map(json_value).collect()
    } else if let Some(pairs) = value.pairs() {
        Value::Object(pairs.into_iter().map(|(name, value)| (key(name), json_value(value))).collect())
    } else if value.type_name() == "NoneType" {
        Value::Null
    } else {
        json!(value.py_repr())
    }
}

fn key(name: ObjectRef<'_>) -> String {
    name.as_str().map_or_else(|| name.py_repr(), str::to_owned)
}

#[cfg(test)]
mod tests {
    use super::*;

    const LIMITS: Limits = Limits { compute_ms: 5_000, wall_ms: 60_000, memory: 64 << 20, calls: 100, output: 1_000 };

    /// Runs `code` with `echo`, which returns its arguments, and `fail`, which raises.
    fn run(code: &str, limits: Limits) -> Value {
        let request = Run { code: code.into(), functions: vec!["echo".into(), "fail".into()], limits };
        execute(&request, |call| {
            Some(match call["name"].as_str() {
                Some("echo") => json!({"value": {"args": call["args"], "kwargs": call["kwargs"]}}),
                _ => json!({"error": "no file a.txt in this snapshot"}),
            })
        })
        .expect("the script ends")
    }

    #[test]
    fn values_survive_the_way_out_and_back() {
        let end = run(
            "v = echo(1, 2.5, 'é', True, None, [1, 'a'], (2, 3), path='x', more={'k': [None]})\n\
             print(v['args'], v['kwargs'])",
            LIMITS,
        );
        assert_eq!(end["error"], Value::Null);
        assert_eq!(
            end["output"],
            "[1, 2.5, 'é', True, None, [1, 'a'], [2, 3]] {'path': 'x', 'more': {'k': [None]}}\n"
        );
        assert_eq!(end["calls"], 1);
    }

    #[test]
    fn an_error_keeps_what_was_printed_and_names_the_line() {
        let end = run("print('before')\nfail('a.txt')", LIMITS);
        assert_eq!(end["output"], "before\n");
        let error = end["error"].as_str().unwrap();
        assert!(error.contains("line 2") && error.contains("ValueError: no file a.txt in this snapshot"), "{error}");
    }

    #[test]
    fn modules_are_there_without_an_import_and_lines_still_count_from_the_script() {
        let end = run("print(re.sub('a', 'b', 'aa'), collections.Counter('aa')['a'])\nimport re\nprint(re.escape('a'))", LIMITS);
        assert_eq!(end["output"], "bb 2\na\n", "{end}");
        for (code, line) in [
            ("nope", "File \"script.py\", line 1"),
            ("x = 1\nprint(1 +)", "File \"script.py\", line 2"),
            ("def f():\n    return nope\n\nf()", "File \"script.py\", line 4"),
        ] {
            let end = run(code, LIMITS);
            assert!(end["error"].as_str().is_some_and(|e| e.contains(line)), "{code}: {end}");
        }
    }

    #[test]
    fn a_script_can_catch_what_a_function_raises() {
        let end = run("try:\n    fail()\nexcept ValueError as e:\n    print('caught', e)", LIMITS);
        assert_eq!(end["output"], "caught no file a.txt in this snapshot\n");
        assert_eq!(end["error"], Value::Null);
    }

    #[test]
    fn names_cairn_did_not_give_are_unknown() {
        for (code, error) in [
            ("serach('x')", "NameError: name 'serach' is not defined"),
            ("print(1", "SyntaxError"),
            ("open('/etc/passwd')", "Error"),
            ("import subprocess", "Error"),
            ("import os\nprint(os.environ['HOME'])", "Error"),
        ] {
            let end = run(code, LIMITS);
            assert!(end["error"].as_str().is_some_and(|e| e.contains(error)), "{code}: {end}");
            assert_eq!(end["output"], "", "{code}");
        }
    }

    #[test]
    fn each_limit_stops_the_script_and_says_which() {
        let endless = run("print('a')\nwhile True:\n    pass", Limits { compute_ms: 200, ..LIMITS });
        assert!(endless["error"].as_str().unwrap().contains("TimeoutError"), "{endless}");
        assert_eq!(endless["output"], "a\n");
        // Counting starts here; the process-wide ceiling would end the other tests with this one.
        monty_alloc::set_hard_limit(None).unwrap();
        let greedy = run("a = []\nwhile True:\n    a.append('x' * 1000000)", Limits { memory: 16 << 20, ..LIMITS });
        assert!(greedy["error"].as_str().unwrap().contains("MemoryError"), "{greedy}");
        let chatty = run("while True:\n    echo()", Limits { calls: 7, ..LIMITS });
        assert!(chatty["error"].as_str().unwrap().contains("7 function calls"), "{chatty}");
        assert_eq!(chatty["calls"], 7);
        let slow = run("print('a')\nwhile True:\n    echo()", Limits { wall_ms: 0, ..LIMITS });
        assert!(slow["error"].as_str().unwrap().contains("TimeoutError: the script ran for 0 s"), "{slow}");
        assert_eq!(slow["output"], "a\n");
    }

    #[test]
    fn long_output_is_cut_and_counted() {
        let end = run("print('é' * 1500)", LIMITS);
        assert_eq!(end["output"].as_str().unwrap().chars().count(), 1_000);
        assert_eq!(end["cut"], 501);
        assert_eq!(end["error"], Value::Null);
    }

    #[test]
    fn cairn_going_away_ends_the_script() {
        let request = Run { code: "echo()\nprint('x')".into(), functions: vec!["echo".into()], limits: LIMITS };
        assert!(execute(&request, |_| None).is_none());
    }
}
