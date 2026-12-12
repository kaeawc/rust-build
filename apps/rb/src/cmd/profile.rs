//! `rb profile split`: where an operation's CPU time goes, by category.
//!
//! Reads `perf script` output (Linux, `perf record -g`) and a category map (`scripts/profile/
//! categories.txt`). Each sample's stack is walked from the leaf up; the sample takes the category
//! of the nearest frame a rule matches (a `memcpy` called from `serde_json` counts as
//! serialization, not as libc). A sample with an `idle` frame anywhere in its stack (a worker
//! parked in `epoll_wait`, a futex) is dropped and reported apart, so waiting isn't counted as work.
//! `perf record` samples on-CPU time only, so a thread blocked on another thread is never sampled
//! and nothing is counted twice. `scripts/profile-op.sh` drives the whole recipe; docs/benchmarks.md
//! ("Where the time goes") has an example.
#![deny(clippy::arithmetic_side_effects)]

use anyhow::Context;
use std::borrow::Cow;
use std::collections::BTreeMap;
use std::io::Read;
use std::path::PathBuf;

#[derive(clap::Subcommand)]
pub(crate) enum Command {
    /// Split `perf script` samples into categories and print a table of shares.
    Split(SplitArgs),
}

#[derive(clap::Args)]
pub(crate) struct SplitArgs {
    /// Category map: `category: pattern …` per line (see scripts/profile/categories.txt).
    #[arg(long)]
    map: PathBuf,
    /// `perf script` output; `-` or nothing reads stdin.
    input: Option<PathBuf>,
    /// Print the table as JSON.
    #[arg(long)]
    json: bool,
}

pub(crate) fn run(c: Command) -> anyhow::Result<()> {
    let Command::Split(a) = c;
    let map = std::fs::read_to_string(&a.map).with_context(|| format!("reading {}", a.map.display()))?;
    let rules = Rules::parse(&map).map_err(|e| anyhow::anyhow!("{}: {e}", a.map.display()))?;
    let text = if let Some(p) = a.input.as_deref().filter(|p| p.as_os_str() != "-") {
        std::fs::read_to_string(p).with_context(|| format!("reading {}", p.display()))?
    } else {
        let mut s = String::new();
        std::io::stdin().read_to_string(&mut s)?;
        s
    };
    let s = split(&text, &rules);
    if s.counted == 0 {
        anyhow::bail!("no samples with a call stack (was perf recorded with -g?)");
    }
    if a.json {
        println!("{}", s.json());
    } else {
        print!("{}", s.table());
    }
    Ok(())
}

/// The category whose samples are dropped instead of counted.
const IDLE: &str = "idle";
/// Samples no rule matches.
const OTHER: &str = "other";

#[derive(Debug, Clone, PartialEq, Eq)]
enum Pattern {
    /// The symbol's path starts with this (`serde_json::`), ignoring `<`, `&`, `mut `, `dyn `.
    Prefix(String),
    /// The symbol contains this anywhere (`has=as+serde::ser::Serialize>`; `+` stands for a space).
    Has(String),
    /// The object the frame is in contains this (`dso=[kernel`).
    Dso(String),
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Rules(Vec<(String, Pattern)>);

impl Rules {
    /// One rule line per category: `category: pattern pattern …`. `#` starts a comment. A pattern
    /// is a symbol path prefix, `has=` (anywhere in the symbol) or `dso=` (the object). The first
    /// pattern in file order that matches a frame names its category.
    pub(crate) fn parse(text: &str) -> Result<Rules, String> {
        let mut rules = Vec::new();
        for (i, line) in text.lines().enumerate() {
            let line = line.split_once('#').map_or(line, |(l, _)| l).trim();
            if line.is_empty() {
                continue;
            }
            let lineno = i.saturating_add(1);
            let (cat, pats) = line.split_once(':').ok_or_else(|| format!("line {lineno}: expected `category: pattern …`"))?;
            let cat = cat.trim();
            if cat.is_empty() {
                return Err(format!("line {lineno}: empty category"));
            }
            // A category name is one token before the colon; `a::b` would mean the colon was a path.
            if pats.starts_with(':') {
                return Err(format!("line {lineno}: expected `category: pattern …`"));
            }
            for p in pats.split_whitespace() {
                let pat = if let Some(d) = p.strip_prefix("dso=") {
                    Pattern::Dso(d.to_string())
                } else if let Some(h) = p.strip_prefix("has=") {
                    Pattern::Has(h.replace('+', " "))
                } else {
                    Pattern::Prefix(p.to_string())
                };
                rules.push((cat.to_string(), pat));
            }
        }
        Ok(Rules(rules))
    }

    /// The category of the first non-idle rule matching `f`.
    fn category(&self, f: &Frame<'_>) -> Option<&str> {
        self.0.iter().find(|(c, p)| c != IDLE && p.matches(f)).map(|(c, _)| c.as_str())
    }

    /// Whether an idle rule matches `f`: anywhere in a stack, it marks the whole sample as waiting.
    fn is_idle(&self, f: &Frame<'_>) -> bool {
        self.0.iter().any(|(c, p)| c == IDLE && p.matches(f))
    }
}

impl Pattern {
    fn matches(&self, f: &Frame<'_>) -> bool {
        let path = f.sym.trim_start_matches(['<', '&']).trim_start_matches("mut ").trim_start_matches("dyn ");
        match self {
            Pattern::Prefix(s) => path.starts_with(s.as_str()),
            Pattern::Has(s) => f.sym.contains(s.as_str()),
            Pattern::Dso(s) => f.dso.contains(s.as_str()),
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
struct Frame<'a> {
    /// Demangled, without the `+0x…` offset or the `[h…]` hash.
    sym: Cow<'a, str>,
    dso: &'a str,
}

/// `\t    55d4e1 rb_server::x::y+0x1f (/path/rb)` → symbol without offset, and the object. perf
/// leaves Rust's v0 symbols (`_RNv…`) mangled; they are demangled here.
fn parse_frame(line: &str) -> Option<Frame<'_>> {
    let (_addr, rest) = line.trim().split_once(' ')?;
    let rest = rest.trim();
    let (sym, dso) = match rest.strip_suffix(')').and_then(|r| r.rfind(" (").map(|i| (r, i))) {
        Some((r, i)) => (r.get(..i)?, r.get(i.checked_add(2)?..)?),
        None => (rest, ""),
    };
    let sym = match sym.rfind("+0x") {
        Some(i) if sym.get(i.checked_add(3)?..).is_some_and(|h| !h.is_empty() && h.bytes().all(|b| b.is_ascii_hexdigit())) => {
            sym.get(..i)?
        }
        _ => sym,
    };
    let sym = match rustc_demangle::try_demangle(sym) {
        Ok(d) => Cow::Owned(format!("{d:#}")),
        Err(_) => Cow::Borrowed(sym),
    };
    Some(Frame { sym, dso })
}

/// Every sample's frames, leaf first. A sample is a header line (no leading whitespace) followed
/// by indented frame lines; a blank line ends it. Inlined frames (`(inlined)`, without
/// `perf script --no-inline`) are skipped: their names have no path, so the function they were
/// inlined into categorizes them.
fn samples(text: &str) -> Vec<Vec<Frame<'_>>> {
    let mut out = Vec::new();
    let mut cur: Option<Vec<Frame<'_>>> = None;
    for line in text.lines() {
        if line.trim().is_empty() {
            out.extend(cur.take());
        } else if line.starts_with([' ', '\t']) {
            if let (Some(c), Some(f)) = (cur.as_mut(), parse_frame(line))
                && f.dso != "inlined"
            {
                c.push(f);
            }
        } else if !line.starts_with('#') {
            out.extend(cur.replace(Vec::new()));
        }
    }
    out.extend(cur);
    out
}

#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Split {
    /// Samples per category, counted ones only.
    pub(crate) by_category: BTreeMap<String, u64>,
    /// Samples counted (everything but idle and stackless ones).
    pub(crate) counted: u64,
    /// Samples in the `idle` category.
    pub(crate) idle: u64,
    /// Samples with no frames (perf recorded without `-g`).
    pub(crate) stackless: u64,
}

pub(crate) fn split(text: &str, rules: &Rules) -> Split {
    let mut s = Split::default();
    for frames in samples(text) {
        if frames.is_empty() {
            s.stackless = s.stackless.saturating_add(1);
            continue;
        }
        if frames.iter().any(|f| rules.is_idle(f)) {
            s.idle = s.idle.saturating_add(1);
            continue;
        }
        let cat = frames.iter().find_map(|f| rules.category(f)).unwrap_or(OTHER);
        s.counted = s.counted.saturating_add(1);
        let n = s.by_category.entry(cat.to_string()).or_default();
        *n = n.saturating_add(1);
    }
    s
}

impl Split {
    /// Rows by share, largest first.
    fn rows(&self) -> Vec<(&str, u64, f64)> {
        let mut rows: Vec<_> = self.by_category.iter().map(|(c, n)| (c.as_str(), *n, pct(*n, self.counted))).collect();
        rows.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(b.0)));
        rows
    }

    fn table(&self) -> String {
        let mut out = format!("{:<24} {:>8} {:>7}\n", "category", "samples", "share");
        for (c, n, p) in self.rows() {
            out.push_str(&format!("{c:<24} {n:>8} {p:>6.1}%\n"));
        }
        out.push_str(&format!("{:<24} {:>8}  (idle dropped: {})\n", "total", self.counted, self.idle));
        out
    }

    fn json(&self) -> serde_json::Value {
        let rows: Vec<_> =
            self.rows().into_iter().map(|(c, n, p)| serde_json::json!({ "category": c, "samples": n, "share": p })).collect();
        serde_json::json!({ "rows": rows, "counted": self.counted, "idle": self.idle, "stackless": self.stackless })
    }
}

fn pct(n: u64, total: u64) -> f64 {
    if total == 0 { 0.0 } else { n as f64 * 100.0 / total as f64 }
}

#[cfg(test)]
mod tests {
    use super::*;

    const MAP: &str = "
# comment
idle: epoll_wait do_epoll_wait   # parked workers
allocator: malloc _int_malloc __rust_alloc
serialization: serde_json:: serde:: has=as+serde::ser::Serialize>
own code: rb_server:: rb_core::
kernel: dso=[kernel
";

    const PERF: &str = "\
rb 100/101 1.000: 1001001 task-clock:ppp:
\tffffffff82307d3f copy_user_generic+0x2f ([kernel.kallsyms])
\t55d4e1 memcpy+0x10 (/usr/lib/libc.so.6)
\t55d4e2 serde_json::ser::format_escaped_str+0x1f (/bin/rb)
\t55d4e3 rb_server::methods::list_users::{{closure}}+0x99 (/bin/rb)

rb 100/102 1.001: 1001001 task-clock:ppp:
\t55d4e4 _int_malloc+0x5 (/usr/lib/libc.so.6)
\t55d4e5 alloc::raw_vec::finish_grow (inlined)
\t55d4e6 <rb_server::store::MemoryStore as rb_server::store::UserStore>::list+0x40 (/bin/rb)

rb 100/103 1.002: 1001001 task-clock:ppp:
\t55d4e7 <rb_server::store::User as serde::ser::Serialize>::serialize+0x1 (/bin/rb)

rb 100/104 1.003: 1001001 task-clock:ppp:
\t55d4e8 core::iter::Filter::next+0x1 (/bin/rb)
\t55d4e9 <rb_server::store::MemoryStore as rb_server::store::UserStore>::list+0x40 (/bin/rb)

rb 100/105 1.004: 1001001 task-clock:ppp:
\tffffffff8231 _raw_spin_unlock+0x1 ([kernel.kallsyms])
\tffffffff8230 do_epoll_wait+0x1 ([kernel.kallsyms])
\t55d4ea tokio::runtime::park+0x1 (/bin/rb)

rb 100/106 1.005: 1001001 task-clock:ppp:
\t55d4eb [unknown] ([unknown])

rb 100/107 1.006: 1001001 task-clock:ppp:
";

    #[test]
    fn parses_frames() {
        assert_eq!(parse_frame("\t55d4 rb_server::x::y+0x1f (/bin/rb)"), Some(Frame { sym: "rb_server::x::y".into(), dso: "/bin/rb" }));
        assert_eq!(parse_frame("\t55d4 <a::B as c::D>::e (inlined)"), Some(Frame { sym: "<a::B as c::D>::e".into(), dso: "inlined" }));
        // `+0x` not followed by hex stays part of the name.
        assert_eq!(parse_frame("  1 weird+0xzz (x)"), Some(Frame { sym: "weird+0xzz".into(), dso: "x" }));
        assert_eq!(parse_frame("  1 no_dso"), Some(Frame { sym: "no_dso".into(), dso: "" }));
        assert_eq!(parse_frame("   lonely"), None);
        // v0 (`_R…`) and legacy (`_ZN…`) symbols are demangled, without the hash.
        assert_eq!(
            parse_frame("\t1 _RNvXs0_NtCsg78Qvx8717U_9rb_server5storeNtB5_11MemoryStoreNtB5_9UserStore4list+0x77 (/bin/rb)").map(|f| f.sym),
            Some("<rb_server::store::MemoryStore as rb_server::store::UserStore>::list".into())
        );
        assert_eq!(
            parse_frame("\t1 _ZN9rb_server5store4list17h0123456789abcdefE+0x1 (/bin/rb)").map(|f| f.sym),
            Some("rb_server::store::list".into())
        );
    }

    #[test]
    fn nearest_categorized_frame_wins_and_idle_is_dropped() {
        let rules = Rules::parse(MAP).expect("map");
        let s = split(PERF, &rules);
        let by: Vec<_> = s.by_category.iter().map(|(c, n)| (c.as_str(), *n)).collect();
        // 1: kernel leaf (copy to user). 2: malloc leaf → allocator. 3: a derived Serialize impl on
        // our own type is serialization, because `has=` comes before `own code`. 4: an un-mapped
        // iterator under our store's list → own code. 6: no rule → other. 5 is idle though its leaf is
        // a kernel frame (epoll_wait is further up), 7 has no stack.
        assert_eq!(by, [("allocator", 1), ("kernel", 1), ("other", 1), ("own code", 1), ("serialization", 1)]);
        assert_eq!((s.counted, s.idle, s.stackless), (5, 1, 1));
    }

    #[test]
    fn rule_order_decides_between_matches() {
        let rules = Rules::parse("a: rb_server::\nb: has=list\n").expect("map");
        let f = Frame { sym: "rb_server::list".into(), dso: "" };
        assert_eq!(rules.category(&f), Some("a"));
        let rules = Rules::parse("b: has=list\na: rb_server::\n").expect("map");
        assert_eq!(rules.category(&f), Some("b"));
    }

    #[test]
    fn bad_maps_name_the_line() {
        assert_eq!(Rules::parse("\n\nno colon here"), Err("line 3: expected `category: pattern …`".into()));
        assert_eq!(Rules::parse(": x"), Err("line 1: empty category".into()));
        assert_eq!(Rules::parse("serde::json"), Err("line 1: expected `category: pattern …`".into()));
    }

    #[test]
    fn table_and_json_list_largest_share_first() {
        let rules = Rules::parse(MAP).expect("map");
        let s = split(PERF, &rules);
        let t = s.table();
        assert!(t.starts_with("category"), "{t}");
        assert!(t.contains("allocator                       1   20.0%"), "{t}");
        assert!(t.ends_with("total                           5  (idle dropped: 1)\n"), "{t}");
        let j = s.json();
        assert_eq!(j["counted"], 5);
        assert_eq!(j["rows"][0]["category"], "allocator");
        assert_eq!(j["rows"].as_array().map(Vec::len), Some(5));
    }

    #[test]
    fn the_shipped_category_map_parses() {
        let map = include_str!("../../../../scripts/profile/categories.txt");
        let rules = Rules::parse(map).expect("scripts/profile/categories.txt");
        assert!(rules.0.iter().any(|(c, _)| c == IDLE), "the shipped map drops idle workers");
        let f = Frame { sym: "rb_server::methods::list_users::{{closure}}".into(), dso: "/bin/rb" };
        assert_eq!(rules.category(&f), Some("own code"));
    }

    /// Property tests (tear-pbt). A failure prints a `PBT_REPLAY=tpbt2_...` line that replays it.
    mod props {
        use super::*;
        use tear_pbt::prelude::*;
        use tear_pbt::property;

        /// Any input splits without panicking, and every sample with frames lands in exactly one
        /// bucket: counted rows sum to `counted`, and nothing is lost or counted twice.
        #[test]
        fn every_sample_lands_in_one_bucket() {
            property((gens::string().max_len(400), gens::string().max_len(120)), |_cx, (text, map): (String, String)| {
                let rules = Rules::parse(&map).unwrap_or(Rules(Vec::new()));
                let s = split(&text, &rules);
                let sum: u64 = s.by_category.values().sum();
                prop_assert_eq!(sum, s.counted);
                let headers = text.lines().filter(|l| !l.trim().is_empty() && !l.starts_with([' ', '\t', '#'])).count() as u64;
                prop_assert_eq!(s.counted + s.idle + s.stackless, headers);
            })
            .check();
        }

        /// Concatenating two captures splits like adding their splits.
        #[test]
        fn captures_add_up() {
            let rules = Rules::parse(MAP).expect("map");
            let block = gens::usize_range(0..=5);
            property(gens::vec(block, 0..=12), |_cx, picks: Vec<usize>| {
                let blocks: Vec<&str> = PERF.split("\n\n").collect();
                let chosen: Vec<&str> = picks.iter().map(|i| blocks[*i % blocks.len()]).collect();
                let whole = split(&chosen.join("\n\n"), &rules);
                let mut parts = Split::default();
                for b in &chosen {
                    let p = split(b, &rules);
                    parts.counted += p.counted;
                    parts.idle += p.idle;
                    parts.stackless += p.stackless;
                    for (c, n) in p.by_category {
                        *parts.by_category.entry(c).or_default() += n;
                    }
                }
                prop_assert_eq!(whole, parts);
            })
            .check();
        }
    }
}
