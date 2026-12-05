//! Canonical model normalization, benchmark priors, auto-refilling quota windows, and UTC day math.

use crate::types::{CanonicalModelRow, QuotaWindow, RateLimitRecord};

pub const MS_PER_DAY: i64 = 86_400_000;

struct PriorEntry {
    canonical_id: &'static str,
    display_name: &'static str,
    family: &'static str,
    benchmark_rank: u32,
    aliases: &'static [&'static str],
}

const BENCHMARK_PRIORS: &[PriorEntry] = &[
    PriorEntry {
        canonical_id: "gpt-6.2-sol",
        display_name: "GPT-6.2 Sol",
        family: "openai",
        benchmark_rank: 10,
        aliases: &["gpt-6.2-sol", "gpt-6.2-sol-codex"],
    },
    PriorEntry {
        canonical_id: "claude-opus-4-5",
        display_name: "Claude Opus 4.5",
        family: "anthropic",
        benchmark_rank: 15,
        aliases: &["claude-opus-4-5", "claude-opus-4.5"],
    },
    PriorEntry {
        canonical_id: "gpt-6.1-terra",
        display_name: "GPT-6.1 Terra",
        family: "openai",
        benchmark_rank: 20,
        aliases: &["gpt-6.1-terra", "gpt-6.1-terra-codex"],
    },
    PriorEntry {
        canonical_id: "claude-sonnet-4-5",
        display_name: "Claude Sonnet 4.5",
        family: "anthropic",
        benchmark_rank: 25,
        aliases: &["claude-sonnet-4-5", "claude-sonnet-4.5", "claude-sonnet-4-5-20250929"],
    },
    PriorEntry {
        canonical_id: "gemini-2.5-pro",
        display_name: "Gemini 2.5 Pro",
        family: "google",
        benchmark_rank: 30,
        aliases: &["gemini-2.5-pro", "gemini-2.5-pro-preview"],
    },
    PriorEntry {
        canonical_id: "o4-mini",
        display_name: "o4-mini",
        family: "openai",
        benchmark_rank: 35,
        aliases: &["o4-mini", "o4-mini-2025-04-16"],
    },
    PriorEntry {
        canonical_id: "gpt-4.1",
        display_name: "GPT-4.1",
        family: "openai",
        benchmark_rank: 40,
        aliases: &["gpt-4.1", "gpt-4.1-2025-04-14"],
    },
    PriorEntry {
        canonical_id: "gpt-4.1-mini",
        display_name: "GPT-4.1 Mini",
        family: "openai",
        benchmark_rank: 45,
        aliases: &["gpt-4.1-mini", "gpt-4.1-mini-2025-04-14"],
    },
    PriorEntry {
        canonical_id: "hermes-4-405b",
        display_name: "Hermes 4 405B",
        family: "nous",
        benchmark_rank: 50,
        aliases: &["hermes-4-405b"],
    },
    PriorEntry {
        canonical_id: "hermes-4-70b",
        display_name: "Hermes 4 70B",
        family: "nous",
        benchmark_rank: 55,
        aliases: &["hermes-4-70b"],
    },
    PriorEntry {
        canonical_id: "claude-haiku-4-5",
        display_name: "Claude Haiku 4.5",
        family: "anthropic",
        benchmark_rank: 60,
        aliases: &["claude-haiku-4-5", "claude-haiku-4.5"],
    },
    PriorEntry {
        canonical_id: "gemini-2.5-flash",
        display_name: "Gemini 2.5 Flash",
        family: "google",
        benchmark_rank: 65,
        aliases: &["gemini-2.5-flash"],
    },
    PriorEntry {
        canonical_id: "hermes-4.3-36b",
        display_name: "Hermes 4.3 36B",
        family: "nous",
        benchmark_rank: 70,
        aliases: &["hermes-4.3-36b"],
    },
    PriorEntry {
        canonical_id: "kimi-k3",
        display_name: "Kimi K3",
        family: "moonshot",
        benchmark_rank: 80,
        aliases: &["kimi-k3", "kimi-k3-instruct"],
    },
    PriorEntry {
        canonical_id: "deepseek-r1",
        display_name: "DeepSeek R1",
        family: "deepseek",
        benchmark_rank: 90,
        aliases: &["deepseek-r1"],
    },
    PriorEntry {
        canonical_id: "deepseek-v3",
        display_name: "DeepSeek V3",
        family: "deepseek",
        benchmark_rank: 95,
        aliases: &["deepseek-v3"],
    },
    PriorEntry {
        canonical_id: "qwen3.5-4b",
        display_name: "Qwen 3.5 4B",
        family: "qwen",
        benchmark_rank: 110,
        aliases: &["qwen3.5-4b", "qwen3.5-4b-instruct"],
    },
    PriorEntry {
        canonical_id: "gemma-4-e4b-it",
        display_name: "Gemma 4 E4B",
        family: "gemma",
        benchmark_rank: 120,
        aliases: &["gemma-4-e4b-it", "gemma-4-e4b"],
    },
];

pub fn seeded_canonical_models() -> Vec<CanonicalModelRow> {
    BENCHMARK_PRIORS
        .iter()
        .map(|p| CanonicalModelRow {
            canonical_id: p.canonical_id.to_string(),
            display_name: p.display_name.to_string(),
            family: p.family.to_string(),
            benchmark_rank: p.benchmark_rank,
        })
        .collect()
}

const TIER_SUFFIXES: &[&str] = &[":free", ":beta", ":exacto", ":extended", ":nitro", ":floor", ":online"];

fn strip_known_tier_suffix(s: &str) -> &str {
    let lower = s.to_ascii_lowercase();
    for suffix in TIER_SUFFIXES {
        if lower.ends_with(suffix) {
            return &s[..s.len() - suffix.len()];
        }
    }
    s
}

/// Normalize a wire model id to a deterministic canonical model entry with benchmark prior.
pub fn canonicalize_wire_model(wire_model_id: &str) -> CanonicalModelRow {
    let raw = wire_model_id.trim();
    let leaf = raw.rsplit('/').next().unwrap_or(raw).trim();
    let no_tier = strip_known_tier_suffix(leaf).trim();

    let mut norm = no_tier.to_ascii_lowercase().replace(['_', ' '], "-");

    for suffix in [
        "-mlx-4bit",
        "-mlx-8bit",
        "-mlx-6bit",
        "-mlx-fp16",
        "-mlx",
        "-4bit",
        "-8bit",
        "-6bit",
        "-fp8",
        "-bf16",
        "-gguf",
    ] {
        if let Some(stripped) = norm.strip_suffix(suffix)
            && !stripped.is_empty()
        {
            norm = stripped.to_string();
        }
    }

    if let Some(prior) = BENCHMARK_PRIORS
        .iter()
        .find(|p| p.canonical_id == norm || p.aliases.contains(&norm.as_str()))
    {
        return CanonicalModelRow {
            canonical_id: prior.canonical_id.to_string(),
            display_name: prior.display_name.to_string(),
            family: prior.family.to_string(),
            benchmark_rank: prior.benchmark_rank,
        };
    }

    let family = infer_family(&norm);
    let display_name = if no_tier.is_empty() {
        raw.to_string()
    } else {
        no_tier.to_string()
    };
    let canonical_id = if norm.is_empty() {
        raw.to_ascii_lowercase()
    } else {
        norm
    };

    CanonicalModelRow {
        canonical_id,
        display_name,
        family: family.to_string(),
        benchmark_rank: 500,
    }
}

fn infer_family(norm: &str) -> &'static str {
    if norm.starts_with("gpt-") || norm.starts_with("o1") || norm.starts_with("o3") || norm.starts_with("o4") {
        "openai"
    } else if norm.starts_with("claude-") {
        "anthropic"
    } else if norm.starts_with("gemini-") {
        "google"
    } else if norm.starts_with("hermes-") {
        "nous"
    } else if norm.starts_with("qwen") {
        "qwen"
    } else if norm.starts_with("gemma") {
        "gemma"
    } else if norm.starts_with("llama") {
        "meta"
    } else if norm.starts_with("deepseek") {
        "deepseek"
    } else if norm.starts_with("kimi") {
        "moonshot"
    } else {
        "other"
    }
}

/// Evaluate a stored rate-limit record at current_ms, automatically refilling capacity once
/// current_ms >= observed_ms + reset_secs * 1000.
pub fn evaluate_quota_window(r: &RateLimitRecord, current_ms: i64) -> QuotaWindow {
    let reset_at_ms = r
        .reset_secs
        .map(|s| r.observed_ms.saturating_add((s as i64).saturating_mul(1000)));
    let refilled = reset_at_ms.is_some_and(|at| current_ms >= at);
    let remaining = if refilled {
        r.limit_val
    } else {
        r.remaining.min(r.limit_val)
    };
    let seconds_until_reset = reset_at_ms.map(|at| {
        if current_ms >= at {
            0
        } else {
            ((at - current_ms) as u64).div_ceil(1000)
        }
    });
    let remaining_fraction = if r.limit_val == 0 {
        0.0
    } else {
        (remaining as f64 / r.limit_val as f64).clamp(0.0, 1.0)
    };

    QuotaWindow {
        provider: r.provider.clone(),
        limit_name: r.limit_name.clone(),
        limit_val: r.limit_val,
        remaining,
        reset_secs: r.reset_secs,
        seconds_until_reset,
        reset_at_ms,
        observed_ms: r.observed_ms,
        refilled,
        remaining_fraction,
    }
}

/// Return epoch ms of 00:00:00.000Z for the UTC day containing ts_ms.
pub fn utc_day_start_ms(ts_ms: i64) -> i64 {
    ts_ms - ts_ms.rem_euclid(MS_PER_DAY)
}

/// Format epoch ms as YYYY-MM-DD in UTC (Howard Hinnant civil-from-days algorithm).
pub fn utc_date_string(ts_ms: i64) -> String {
    let days = ts_ms.div_euclid(MS_PER_DAY);
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = (z - era * 146_097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = y + i64::from(m <= 2);
    format!("{year:04}-{m:02}-{d:02}")
}

/// Determine whether a provider URL targets localhost (auto-probed rather than assumed online).
pub fn is_local_url(url: &str) -> bool {
    let lower = url.trim().to_ascii_lowercase();
    let rest = lower
        .strip_prefix("http://")
        .or_else(|| lower.strip_prefix("https://"))
        .unwrap_or(&lower);
    let host_port = rest.split('/').next().unwrap_or("");
    let host = if let Some(bracketed) = host_port.strip_prefix('[') {
        bracketed.split(']').next().unwrap_or("")
    } else {
        host_port.split(':').next().unwrap_or("")
    };
    matches!(host, "127.0.0.1" | "localhost" | "::1")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canonicalize_collapses_overlapping_offerings_and_priors() {
        let a = canonicalize_wire_model("gpt-4.1");
        let b = canonicalize_wire_model("openai/gpt-4.1");
        let c = canonicalize_wire_model("gpt-4.1-2025-04-14");
        assert_eq!(a.canonical_id, "gpt-4.1");
        assert_eq!(a, b);
        assert_eq!(a, c);
        assert_eq!(a.benchmark_rank, 40);

        let h_free = canonicalize_wire_model("Hermes-4-70B:free");
        let h_paid = canonicalize_wire_model("Hermes-4-70B");
        assert_eq!(h_free.canonical_id, "hermes-4-70b");
        assert_eq!(h_free, h_paid);

        let q_mlx = canonicalize_wire_model("mlx-community/Qwen3.5-4B-MLX-4bit");
        let q_cloud = canonicalize_wire_model("Qwen/Qwen3.5-4B");
        assert_eq!(q_mlx.canonical_id, "qwen3.5-4b");
        assert_eq!(q_mlx, q_cloud);

        // Parameter-size colon tags (e.g. Ollama) must stay distinct.
        let l8 = canonicalize_wire_model("llama3:8b");
        let l70 = canonicalize_wire_model("llama3:70b");
        assert_ne!(l8.canonical_id, l70.canonical_id);
        assert_eq!(l8.canonical_id, "llama3:8b");
        assert_eq!(l70.canonical_id, "llama3:70b");
    }

    #[test]
    fn evaluate_quota_window_refills_after_expiry() {
        let rec = RateLimitRecord {
            provider: "openai".into(),
            limit_name: "requests".into(),
            limit_val: 100,
            remaining: 0,
            reset_secs: Some(60),
            observed_ms: 10_000,
        };

        let active = evaluate_quota_window(&rec, 40_000);
        assert!(!active.refilled);
        assert_eq!(active.remaining, 0);
        assert_eq!(active.seconds_until_reset, Some(30));
        assert!((active.remaining_fraction - 0.0).abs() < 1e-9);

        let expired = evaluate_quota_window(&rec, 70_000);
        assert!(expired.refilled);
        assert_eq!(expired.remaining, 100);
        assert_eq!(expired.seconds_until_reset, Some(0));
        assert!((expired.remaining_fraction - 1.0).abs() < 1e-9);
    }

    #[test]
    fn utc_day_math_is_exact() {
        let ts = 1_796_484_600_000i64;
        assert_eq!(utc_date_string(ts), "2026-12-05");
        let start = utc_day_start_ms(ts);
        assert_eq!(utc_date_string(start), "2026-12-05");
        assert_eq!(start % MS_PER_DAY, 0);
        assert_eq!(utc_date_string(start - 1), "2026-12-04");
    }
}
