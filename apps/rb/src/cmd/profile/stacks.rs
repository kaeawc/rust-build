//! Sampled stacks → share of time per category: the analysis half of `rb profile`
//! (docs/profiling.md).
//!
//! Input is `perf script` text (Linux) or folded stacks (`frame;frame;leaf count`, what
//! `inferno-collapse-*` and `stackcollapse-*` print, e.g. from macOS `sample`). Each sample takes
//! the category of the frame nearest its leaf that the map names, so a `memcpy` under
//! `serde_json` counts as serialization, not as libc. A sample with any frame mapped to `idle` (a
//! parked worker, a thread blocked on another thread's lock) is dropped instead, so waiting isn't
//! counted beside the work it waits for.
//!
//! Sample counts come from files, so the sums are checked math.
#![deny(clippy::arithmetic_side_effects)]

use std::collections::BTreeMap;

/// The category whose samples are dropped from the total.
pub(crate) const IDLE: &str = "idle";
/// Where a sample goes when no frame in it is mapped.
pub(crate) const OTHER: &str = "other";

/// One stack frame: the symbol and, from `perf script`, the binary it lives in.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Frame {
    pub sym: String,
    pub dso: Option<String>,
}

/// One stack, leaf first, with how many samples it stands for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct Sample {
    pub frames: Vec<Frame>,
    pub weight: u64,
}

/// Parses `perf script` output or folded stacks, whichever `input` is. Lines that fit neither
/// are skipped.
pub(crate) fn parse(input: &str) -> Vec<Sample> {
    let perf = input.lines().any(|l| l.starts_with([' ', '\t']) && !l.trim().is_empty());
    if perf { parse_perf_script(input) } else { parse_folded(input) }
}

/// `perf script`'s default text: a header line per sample, then one indented line per frame
/// (`addr sym+0xoff (dso)`, leaf first), then a blank line. Each sample counts once.
fn parse_perf_script(input: &str) -> Vec<Sample> {
    let mut out = Vec::new();
    let mut frames = Vec::new();
    for line in input.lines() {
        if line.starts_with([' ', '\t']) && !line.trim().is_empty() {
            frames.push(parse_frame(line.trim()));
        } else if !frames.is_empty() {
            out.push(Sample { frames: std::mem::take(&mut frames), weight: 1 });
        }
    }
    if !frames.is_empty() {
        out.push(Sample { frames, weight: 1 });
    }
    out
}

/// One `perf script` frame line, already trimmed: `55d0c1a2 rb_server::f+0x44 (/path/rb)`.
fn parse_frame(line: &str) -> Frame {
    let rest = match line.split_once(char::is_whitespace) {
        Some((addr, rest)) if !addr.is_empty() && addr.bytes().all(|b| b.is_ascii_hexdigit()) => rest.trim(),
        _ => line,
    };
    let (sym, dso) = match rest.strip_suffix(')').and_then(|r| r.rsplit_once(" (")) {
        // An inlined frame has no binary of its own; its callers name the one it is in.
        Some((sym, "inlined")) => (sym.trim(), None),
        Some((sym, dso)) => (sym.trim(), Some(dso.to_string())),
        None => (rest, None),
    };
    let sym = match sym.rsplit_once("+0x") {
        Some((name, off)) if !off.is_empty() && off.bytes().all(|b| b.is_ascii_hexdigit()) => name,
        _ => sym,
    };
    Frame { sym: demangle(sym), dso }
}

/// Rust symbols, legacy (`_ZN…E`) or v0 (`_R…`), as paths without hashes; anything else as is.
fn demangle(sym: &str) -> String {
    match rustc_demangle::try_demangle(sym) {
        Ok(d) => format!("{d:#}"),
        Err(_) => sym.to_string(),
    }
}

/// Folded stacks: `root;…;leaf count` per line. A `_[k]` suffix (inferno's kernel marker) puts
/// the frame in the kernel.
fn parse_folded(input: &str) -> Vec<Sample> {
    input
        .lines()
        .filter_map(|line| {
            let (stack, count) = line.trim_end().rsplit_once(' ')?;
            let weight = count.parse::<u64>().ok()?;
            let frames: Vec<Frame> = stack.split(';').rev().filter(|f| !f.is_empty()).map(folded_frame).collect();
            (!frames.is_empty()).then_some(Sample { frames, weight })
        })
        .collect()
}

fn folded_frame(f: &str) -> Frame {
    match f.strip_suffix("_[k]") {
        Some(sym) => Frame { sym: sym.to_string(), dso: Some("[kernel.kallsyms]".into()) },
        None => Frame { sym: demangle(f), dso: None },
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Pattern {
    /// The symbol, without leading `<`, `&` or `mut `/`dyn `, starts with this.
    Sym(String),
    /// The binary's path contains this (`dso:` in the map).
    Dso(String),
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Rule {
    pattern: Pattern,
    category: String,
}

/// The crate-to-category map: one `pattern<TAB>category` per line, `#` comments. A pattern is a
/// symbol prefix (`serde_json::`, `malloc`) or `dso:` and part of a binary's path. When several
/// patterns match one frame, the longest wins, so `tokio::time::sleep` can override `tokio::`.
#[derive(Clone, Debug, Default)]
pub(crate) struct Rules(Vec<Rule>);

/// The map `rb profile categorize` uses without `--map`.
pub(crate) const DEFAULT_MAP: &str = include_str!("categories.tsv");

impl Rules {
    pub(crate) fn parse(text: &str) -> Result<Rules, String> {
        let mut rules = Vec::new();
        for (i, line) in text.lines().enumerate() {
            let line = line.trim_start();
            if line.trim_end().is_empty() || line.starts_with('#') {
                continue;
            }
            let (pattern, category) =
                line.split_once('\t').ok_or_else(|| format!("line {}: want `pattern<TAB>category`", i.saturating_add(1)))?;
            let (pattern, category) = (pattern.trim(), category.trim());
            if pattern.is_empty() || category.is_empty() {
                return Err(format!("line {}: empty pattern or category", i.saturating_add(1)));
            }
            let pattern = match pattern.strip_prefix("dso:") {
                Some(d) => Pattern::Dso(d.to_string()),
                None => Pattern::Sym(pattern.to_string()),
            };
            rules.push(Rule { pattern, category: category.to_string() });
        }
        Ok(Rules(rules))
    }

    /// The category of the longest pattern matching `f`.
    fn category_of(&self, f: &Frame) -> Option<&str> {
        let sym = normalize(&f.sym);
        self.0
            .iter()
            .filter_map(|r| {
                let len = match &r.pattern {
                    Pattern::Sym(p) => sym.starts_with(p.as_str()).then_some(p.len()),
                    Pattern::Dso(p) => f.dso.as_deref().is_some_and(|d| d.contains(p.as_str())).then_some(p.len()),
                }?;
                Some((len, r.category.as_str()))
            })
            .max_by_key(|(len, _)| *len)
            .map(|(_, c)| c)
    }

    /// The sample's category: `idle` if any frame is idle, else that of the nearest mapped frame
    /// to the leaf, else [`OTHER`].
    pub(crate) fn categorize(&self, s: &Sample) -> &str {
        let cats: Vec<Option<&str>> = s.frames.iter().map(|f| self.category_of(f)).collect();
        if cats.contains(&Some(IDLE)) {
            return IDLE;
        }
        cats.into_iter().flatten().next().unwrap_or(OTHER)
    }
}

/// `<alloc::vec::Vec<T> as Drop>::drop` → `alloc::vec::Vec<T> as Drop>::drop`: impl blocks and
/// references start with the type's path, which is what the map names.
fn normalize(sym: &str) -> &str {
    let mut s = sym.trim_start();
    loop {
        let next = s.trim_start_matches(['<', '&', '*', ' ']);
        let next = next.strip_prefix("mut ").or_else(|| next.strip_prefix("dyn ")).unwrap_or(next);
        if next.len() == s.len() {
            return s;
        }
        s = next;
    }
}

/// Samples per category, and what was left out.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Report {
    /// Category and samples, most first (ties by name). Excludes `idle`.
    pub rows: Vec<(String, u64)>,
    /// Samples counted in `rows`.
    pub total: u64,
    /// Samples dropped as idle.
    pub idle: u64,
    /// Leaf symbols of the [`OTHER`] samples, most first: what to add to the map next.
    pub unmapped: Vec<(String, u64)>,
}

pub(crate) fn report(samples: &[Sample], rules: &Rules) -> Report {
    let mut by_cat: BTreeMap<&str, u64> = BTreeMap::new();
    let mut unmapped: BTreeMap<&str, u64> = BTreeMap::new();
    let mut r = Report::default();
    for s in samples {
        let cat = rules.categorize(s);
        if cat == IDLE {
            r.idle = r.idle.saturating_add(s.weight);
            continue;
        }
        r.total = r.total.saturating_add(s.weight);
        let n = by_cat.entry(cat).or_default();
        *n = n.saturating_add(s.weight);
        if cat == OTHER
            && let Some(leaf) = s.frames.first()
        {
            let n = unmapped.entry(leaf.sym.as_str()).or_default();
            *n = n.saturating_add(s.weight);
        }
    }
    r.rows = sorted(by_cat);
    r.unmapped = sorted(unmapped);
    r
}

fn sorted(m: BTreeMap<&str, u64>) -> Vec<(String, u64)> {
    let mut v: Vec<(String, u64)> = m.into_iter().map(|(k, n)| (k.to_string(), n)).collect();
    v.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    v
}

/// `n` of `total` as a percentage (0 when `total` is 0).
#[expect(clippy::cast_precision_loss, reason = "a display percentage")]
pub(crate) fn share(n: u64, total: u64) -> f64 {
    if total == 0 { 0.0 } else { n as f64 * 100.0 / total as f64 }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PERF: &str = "\
rb 4242/4250 100.000001:    1001001 cpu-clock:ppp: \n\
\t    55d0c1a2b3c4 rb_server::store::MemoryStore::list+0x44 (/work/target/profiling/rb)\n\
\t    55d0c1a2b000 <rb_server::store::MemoryStore as rb_server::store::UserStore>::list+0x10 (/work/target/profiling/rb)\n\
\t    55d0c1a20000 hyper::proto::h1::dispatch::Dispatcher::poll_loop+0x99 (/work/target/profiling/rb)\n\
\n\
rb 4242/4251 100.001002:    1001001 cpu-clock:ppp: \n\
\t    7f00000010 __memmove_avx_unaligned_erms+0x1d (/usr/lib/x86_64-linux-gnu/libc.so.6)\n\
\t    55d0c1a30000 serde_json::ser::format_escaped_str+0x20 (/work/target/profiling/rb)\n\
\n\
rb 4242/4252 100.002003:    1001001 cpu-clock:ppp: \n\
\t    ffffffff81000000 do_syscall_64+0x5d ([kernel.kallsyms])\n\
\t    7f00000020 epoll_wait+0x10 (/usr/lib/x86_64-linux-gnu/libc.so.6)\n\
\t    55d0c1a40000 mio::poll::Poll::poll+0x30 (/work/target/profiling/rb)\n\
\n\
rb 4242/4253 100.003004:    1001001 cpu-clock:ppp: \n\
\t    7f00000030 [unknown] (/usr/lib/x86_64-linux-gnu/libc.so.6)\n";

    fn rules() -> Rules {
        Rules::parse(
            "# test map\n\
             rb_server::\town code\n\
             hyper::\tframework\n\
             serde_json::\tserialization\n\
             mio::poll::Poll::poll\tidle\n\
             dso:[kernel.kallsyms]\tkernel\n",
        )
        .expect("map")
    }

    #[test]
    fn perf_script_frames_keep_symbol_and_binary_without_offset() {
        let s = parse(PERF);
        assert_eq!(s.len(), 4);
        assert_eq!(
            s[0].frames[0],
            Frame { sym: "rb_server::store::MemoryStore::list".into(), dso: Some("/work/target/profiling/rb".into()) }
        );
        assert_eq!(s[0].frames.len(), 3);
        assert_eq!(s[2].frames[0].dso.as_deref(), Some("[kernel.kallsyms]"));
        assert_eq!(s[3].frames[0].sym, "[unknown]");
        assert!(s.iter().all(|s| s.weight == 1));
    }

    #[test]
    fn mangled_rust_symbols_are_demangled_and_inlined_frames_have_no_binary() {
        let f = parse_frame("55d0 _RNvNtCs1234_9rb_server7methods10users_list+0x6d7 (/work/rb)");
        assert_eq!(f, Frame { sym: "rb_server::methods::users_list".into(), dso: Some("/work/rb".into()) });
        let f = parse_frame("55d0 _ZN9rb_server5store4list17h0123456789abcdefE+0x1 (/work/rb)");
        assert_eq!(f.sym, "rb_server::store::list");
        assert_eq!(parse_frame("55d0 list+0x77 (inlined)"), Frame { sym: "list".into(), dso: None });
        assert_eq!(parse("main;_RNvCs1234_5serde4json 1\n")[0].frames[0].sym, "serde::json");
    }

    #[test]
    fn nearest_mapped_frame_wins_and_idle_drops_the_sample() {
        let r = report(&parse(PERF), &rules());
        assert_eq!(r.rows, vec![("other".into(), 1), ("own code".into(), 1), ("serialization".into(), 1)]);
        assert_eq!((r.total, r.idle), (3, 1), "the parked poll is idle though its leaf is in the kernel");
        assert_eq!(r.unmapped, vec![("[unknown]".into(), 1)]);
    }

    #[test]
    fn longest_pattern_wins_and_impl_blocks_match_their_type() {
        let rules = Rules::parse("tokio::\truntime\ntokio::time::sleep\tsleep\nalloc::\tallocator\n").expect("map");
        let cat = |sym: &str| rules.categorize(&Sample { frames: vec![Frame { sym: sym.into(), dso: None }], weight: 1 }).to_string();
        assert_eq!(cat("tokio::runtime::task::raw::poll"), "runtime");
        assert_eq!(cat("tokio::time::sleep::Sleep::new_timeout"), "sleep");
        assert_eq!(cat("<alloc::vec::Vec<u8> as core::ops::drop::Drop>::drop"), "allocator");
        assert_eq!(cat("<&mut dyn tokio::io::AsyncRead as Foo>::read"), "runtime");
        assert_eq!(cat("core::ptr::drop_in_place"), OTHER);
    }

    #[test]
    fn folded_stacks_are_root_first_with_counts_and_kernel_marks() {
        let s = parse("main;serde_json::to_string;malloc 7\nmain;write_[k] 2\nnot a sample\n;; 3\n");
        assert_eq!(s.len(), 2);
        assert_eq!(s[0].weight, 7);
        assert_eq!(s[0].frames.iter().map(|f| f.sym.as_str()).collect::<Vec<_>>(), ["malloc", "serde_json::to_string", "main"]);
        assert_eq!(s[1].frames[0], Frame { sym: "write".into(), dso: Some("[kernel.kallsyms]".into()) });
    }

    #[test]
    fn map_errors_name_the_line() {
        assert_eq!(Rules::parse("# c\n\nfoo bar\n").expect_err("no tab"), "line 3: want `pattern<TAB>category`");
        assert_eq!(Rules::parse("foo\t \n").expect_err("empty"), "line 1: empty pattern or category");
    }

    #[test]
    fn the_default_map_parses_and_covers_the_usual_crates() {
        let rules = Rules::parse(DEFAULT_MAP).expect("default map");
        let cat = |sym: &str| rules.categorize(&Sample { frames: vec![Frame { sym: sym.into(), dso: None }], weight: 1 }).to_string();
        assert_eq!(cat("rb_server::methods::list_users"), "own code");
        assert_eq!(cat("serde_json::ser::to_string"), "serialization");
        assert_eq!(cat("hyper::proto::h1::role::encode_headers"), "http framework");
        assert_eq!(cat("_int_malloc"), "allocator");
        assert_eq!(cat("tokio::runtime::scheduler::multi_thread::park::Parker::park"), IDLE);
    }

    #[test]
    fn share_is_a_percentage_and_zero_of_nothing() {
        assert!((share(1, 4) - 25.0).abs() < f64::EPSILON);
        assert!(share(3, 0).abs() < f64::EPSILON);
    }

    mod props {
        use super::*;
        use tear_pbt::prelude::*;
        use tear_pbt::property;

        /// Any text parses without panicking, and the report accounts for every sample's weight
        /// exactly once: counted rows sum to `total`, and `total + idle` is all the weight.
        #[test]
        fn report_accounts_for_every_sample() {
            let input = gens::one_of(vec![
                gens::string().max_len(200),
                gens::vec(gens::tuple((gens::string().max_len(30), gens::u32_range(0..=1000))), 0..=7)
                    .map(|lines| lines.iter().map(|(s, n)| format!("{};tokio::runtime::park;{s} {n}\n", "main")).collect::<String>()),
            ]);
            property(input, |cx, input: String| {
                let samples = parse(&input);
                let r = report(&samples, &Rules::parse(DEFAULT_MAP).expect("map"));
                let all: u64 = samples.iter().map(|s| s.weight).sum();
                prop_assert_eq!(r.rows.iter().map(|(_, n)| n).sum::<u64>(), r.total);
                prop_assert_eq!(r.total.saturating_add(r.idle), all);
                if !samples.is_empty() {
                    cx.collect("samples");
                }
            })
            .check();
        }

        /// Folded stacks round-trip: writing samples out folded and parsing them back gives the
        /// same frames and weights.
        #[test]
        fn folded_round_trips() {
            let frame = gens::string().min_len(1).max_len(20).filter(|f: &String| {
                !f.contains([';', '\n', '\r', ' '])
                    && !f.ends_with("_[k]")
                    && f.trim() == f.as_str()
                    && rustc_demangle::try_demangle(f).is_err()
            });
            let sample = gens::tuple((gens::vec(frame, 1..=5), gens::u32_range(0..=u32::MAX)));
            property(gens::vec(sample, 0..=5), |_cx, samples: Vec<(Vec<String>, u32)>| {
                let text: String = samples.iter().map(|(fs, n)| format!("{} {n}\n", fs.join(";"))).collect();
                let want: Vec<Sample> = samples
                    .iter()
                    .map(|(fs, n)| Sample {
                        frames: fs.iter().rev().map(|f| Frame { sym: f.clone(), dso: None }).collect(),
                        weight: u64::from(*n),
                    })
                    .collect();
                prop_assert_eq!(parse_folded(&text), want);
            })
            .check();
        }
    }
}
