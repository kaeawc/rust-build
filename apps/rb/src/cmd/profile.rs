//! `rb profile`: the two halves of the per-operation profiling recipe (docs/profiling.md,
//! `scripts/profile-op.sh`).
//!
//! `call` times one capability-table method against a running server over one persistent
//! HTTP/1.1 connection: warm-up calls, then N timed calls reported as median and p90, or a tight
//! loop for a sampler to record. `categorize` reads the sampler's stacks and prints each
//! category's share of the time ([`stacks`]).

mod stacks;

use crate::tlsargs::ClientTls;
use anyhow::{Context as _, bail};
use bytes::Bytes;
use http::{HeaderValue, Method, header};
use rb_core::clock::{Clock as _, System};
use rb_core::stats::Latencies;
use std::io::Read as _;
use std::path::PathBuf;
use std::time::Duration;

#[derive(clap::Subcommand)]
pub(crate) enum Command {
    /// Time one method over one persistent connection (median, p90), or call it in a tight loop.
    Call(CallArgs),
    /// Split sampled stacks (`perf script` output or folded stacks, on stdin) into categories.
    Categorize(CategorizeArgs),
}

#[derive(clap::Args)]
pub(crate) struct CallArgs {
    /// Method name, e.g. `users.list`.
    method: String,
    /// Parameters as `key=value` (typed by the method's table entry).
    params: Vec<String>,
    /// Parameters as one JSON object (merged under any `key=value` pairs).
    #[arg(long)]
    params_json: Option<String>,
    /// The server.
    #[arg(long, env = "RB_URL", default_value = "http://127.0.0.1:8080")]
    url: String,
    /// Untimed calls first, on the same connection.
    #[arg(long, default_value_t = 1)]
    warmup: u64,
    /// Timed calls.
    #[arg(short = 'n', long, default_value_t = 50)]
    calls: u64,
    /// Instead of timing `-n` calls, call back to back for this long (while a sampler records).
    #[arg(long = "loop", value_parser = super::duration, value_name = "DURATION")]
    loop_for: Option<Duration>,
    /// Print the result as one JSON object.
    #[arg(long)]
    json: bool,
    #[command(flatten)]
    tls: ClientTls,
}

#[derive(clap::Args)]
pub(crate) struct CategorizeArgs {
    /// Crate-to-category map (`pattern<TAB>category` lines); the built-in one if omitted.
    #[arg(long)]
    map: Option<PathBuf>,
    /// Also list this many leaf symbols that no category claimed (what to map next).
    #[arg(long, default_value_t = 5)]
    unmapped: usize,
    /// Print the result as one JSON object.
    #[arg(long)]
    json: bool,
}

pub(crate) async fn run(c: Command) -> anyhow::Result<()> {
    match c {
        Command::Call(a) => call(a).await,
        Command::Categorize(a) => categorize(&a),
    }
}

/// Median, p90 and range of the timed calls.
#[derive(Debug, PartialEq)]
struct Summary {
    calls: usize,
    median: Duration,
    p90: Duration,
    min: Duration,
    max: Duration,
}

fn summarize(mut l: Latencies) -> Summary {
    Summary { calls: l.count(), median: l.percentile(50.0), p90: l.percentile(90.0), min: l.percentile(0.0), max: l.percentile(100.0) }
}

fn ms(d: Duration) -> f64 {
    d.as_secs_f64() * 1e3
}

async fn call(a: CallArgs) -> anyhow::Result<()> {
    // HTTP/1.1 and one idle connection: every call after the first reuses the same socket.
    let client = rb_client::HttpClient::new(rb_client::ClientOptions {
        tls: a.tls.options()?,
        http1_only: true,
        pool_max_idle_per_host: 1,
        ..Default::default()
    })?;
    let params = super::call::parse_params(&a.method, a.params_json.as_deref(), &a.params)?;
    let body = Bytes::from(serde_json::to_vec(&params)?);
    let url = format!("{}/api/call/{}", a.url.trim_end_matches('/'), a.method);
    let headers = [(header::CONTENT_TYPE, HeaderValue::from_static("application/json"))];
    let once = || async {
        let r = client.send(Method::POST, &url, &headers, Some(body.clone())).await.with_context(|| format!("POST {url}"))?;
        if !r.status.is_success() {
            bail!("{} answered {}: {}", a.method, r.status, r.text());
        }
        Ok(())
    };
    for _ in 0..a.warmup {
        once().await?;
    }
    let clock = System;
    if let Some(d) = a.loop_for {
        let (start, mut n) = (clock.now(), 0u64);
        while clock.now().saturating_duration_since(start) < d {
            once().await?;
            n = n.saturating_add(1);
        }
        let secs = clock.now().saturating_duration_since(start).as_secs_f64();
        #[expect(clippy::cast_precision_loss, reason = "a display rate")]
        let rate = n as f64 / secs.max(f64::EPSILON);
        if a.json {
            println!("{}", serde_json::json!({"method": a.method, "calls": n, "secs": secs, "callsPerSec": rate}));
        } else {
            println!("{}  {n} calls in {secs:.2}s ({rate:.0}/s)", a.method);
        }
        return Ok(());
    }
    let mut lat = Latencies::default();
    for _ in 0..a.calls {
        let start = clock.now();
        once().await?;
        lat.record(clock.now().saturating_duration_since(start), Some(200));
    }
    let s = summarize(lat);
    if a.json {
        println!(
            "{}",
            serde_json::json!({
                "method": a.method, "calls": s.calls, "warmup": a.warmup, "medianMs": ms(s.median), "p90Ms": ms(s.p90),
                "minMs": ms(s.min), "maxMs": ms(s.max),
            })
        );
    } else {
        println!(
            "{}  n={}  median {:.3} ms  p90 {:.3} ms  (min {:.3}, max {:.3})",
            a.method,
            s.calls,
            ms(s.median),
            ms(s.p90),
            ms(s.min),
            ms(s.max)
        );
    }
    Ok(())
}

fn categorize(a: &CategorizeArgs) -> anyhow::Result<()> {
    let map = match &a.map {
        Some(p) => std::fs::read_to_string(p).with_context(|| format!("reading {}", p.display()))?,
        None => stacks::DEFAULT_MAP.to_string(),
    };
    let rules = stacks::Rules::parse(&map).map_err(|e| anyhow::anyhow!("map: {e}"))?;
    let mut input = String::new();
    std::io::stdin().read_to_string(&mut input).context("reading stacks from stdin")?;
    let r = stacks::report(&stacks::parse(&input), &rules);
    if r.total == 0 && r.idle == 0 {
        bail!("no samples on stdin (expected `perf script` output or folded stacks)");
    }
    print!("{}", render(&r, a.unmapped, a.json));
    Ok(())
}

fn render(r: &stacks::Report, unmapped: usize, json: bool) -> String {
    let unmapped = r.unmapped.iter().take(unmapped);
    if json {
        let rows: Vec<_> =
            r.rows.iter().map(|(c, n)| serde_json::json!({"category": c, "samples": n, "share": stacks::share(*n, r.total)})).collect();
        let leaves: Vec<_> = unmapped.map(|(s, n)| serde_json::json!({"symbol": s, "samples": n})).collect();
        return format!("{}\n", serde_json::json!({"samples": r.total, "idle": r.idle, "categories": rows, "unmapped": leaves}));
    }
    let mut out = String::from("| Category | Samples | Share |\n| --- | --- | --- |\n");
    for (c, n) in &r.rows {
        out.push_str(&format!("| {c} | {n} | {:.1}% |\n", stacks::share(*n, r.total)));
    }
    out.push_str(&format!("\n{} samples counted, {} dropped as idle.\n", r.total, r.idle));
    let mut leaves = unmapped.peekable();
    if leaves.peek().is_some() {
        out.push_str("Unmapped leaves (add them to the map):\n");
        for (s, n) in leaves {
            out.push_str(&format!("  {n:>6}  {s}\n"));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn summary_is_median_and_p90_by_nearest_rank() {
        let mut l = Latencies::default();
        for ms in (1..=10).rev() {
            l.record(Duration::from_millis(ms), Some(200));
        }
        assert_eq!(
            summarize(l),
            Summary {
                calls: 10,
                median: Duration::from_millis(5),
                p90: Duration::from_millis(9),
                min: Duration::from_millis(1),
                max: Duration::from_millis(10),
            }
        );
    }

    #[test]
    fn render_prints_a_markdown_table_with_shares_and_unmapped_leaves() {
        let r = stacks::Report {
            rows: vec![("own code".into(), 3), ("other".into(), 1)],
            total: 4,
            idle: 2,
            unmapped: vec![("[unknown]".into(), 1), ("memcpy".into(), 1)],
        };
        let text = render(&r, 1, false);
        assert!(
            text.starts_with("| Category | Samples | Share |\n| --- | --- | --- |\n| own code | 3 | 75.0% |\n| other | 1 | 25.0% |\n"),
            "{text}"
        );
        assert!(text.contains("4 samples counted, 2 dropped as idle."), "{text}");
        assert!(text.contains("  1  [unknown]") && !text.contains("memcpy"), "{text}");
        let v: serde_json::Value = serde_json::from_str(&render(&r, 5, true)).expect("json");
        assert_eq!(v["categories"][0], serde_json::json!({"category": "own code", "samples": 3, "share": 75.0}));
        assert_eq!(v["unmapped"].as_array().map(Vec::len), Some(2));
    }
}
