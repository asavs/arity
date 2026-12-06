//! Plan catalog: groups wire endpoints into plans, orders a model's routes, and builds usage meters.
//!
//! Pure over its inputs (including the clock) so frontends render what it returns and decide nothing.
//! The exception is `probe_local_models`, which asks local endpoints what they serve.

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::time::Duration;

use serde::Serialize;

use crate::ffi::UiModelOption;
use crate::secrets;
use crate::types::{
    AllowanceSetting, DailyModelUsage, ProviderConfig, RateLimitRecord, RoutePreference,
};

pub const DAY_MS: i64 = 86_400_000;

const OPENAI_BASE: &str = "https://api.openai.com/v1";
const OPENCODE_ZEN_BASE: &str = "https://opencode.ai/inference/openai/v1";
const OPENCODE_GO_BASE: &str = "https://opencode.ai/inference/go/openai/v1";
const NOUS_BASE: &str = "https://inference-api.nousresearch.com/v1";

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

pub fn provider_is_ready(data_dir: &Path, p: &ProviderConfig) -> bool {
    if p.name == "codex" {
        secrets::codex_auth::signed_in(data_dir)
    } else if p.needs_key {
        secrets::keys::get(data_dir, &p.key_name).is_some()
    } else {
        true
    }
}

/// What each local provider answered on `GET {url}/models`: its model ids, or `None` when it
/// did not answer. Remote providers are never probed.
pub type LocalProbes = HashMap<String, Option<Vec<String>>>;

pub fn probe_local_models(providers: &[ProviderConfig], timeout: Duration) -> LocalProbes {
    let Ok(http) = reqwest::blocking::Client::builder()
        .connect_timeout(timeout)
        .timeout(timeout)
        .build()
    else {
        return LocalProbes::new();
    };
    providers
        .iter()
        .filter(|p| is_local_url(&p.url))
        .map(|p| {
            let endpoint = format!("{}/models", p.url.trim_end_matches('/'));
            let models = http
                .get(&endpoint)
                .send()
                .ok()
                .filter(|resp| resp.status().is_success())
                .and_then(|resp| resp.json::<serde_json::Value>().ok())
                .and_then(|val| {
                    let ids = val.get("data")?.as_array()?.iter().filter_map(|item| {
                        let id = item.get("id")?.as_str()?.trim();
                        (!id.is_empty()).then(|| id.to_string())
                    });
                    Some(ids.collect())
                });
            (p.name.clone(), models)
        })
        .collect()
}

/// Signed in or keyed, and for a local endpoint, last seen answering.
pub fn endpoint_is_ready(data_dir: &Path, p: &ProviderConfig, probes: &LocalProbes) -> bool {
    provider_is_ready(data_dir, p)
        && (!is_local_url(&p.url) || probes.get(&p.name).is_some_and(Option::is_some))
}

/// Models on provider rows, after any models a local provider reported. A local provider is
/// ready only once a probe found it answering, so a stopped MLX server never looks connected.
pub fn configured_models(
    data_dir: &Path,
    providers: &[ProviderConfig],
    probes: &LocalProbes,
) -> Vec<UiModelOption> {
    let mut out = Vec::new();
    for p in providers {
        let local = is_local_url(&p.url);
        let probe = probes.get(&p.name).and_then(Option::as_ref);
        let ready = endpoint_is_ready(data_dir, p, probes);
        let mut seen = HashSet::new();
        for m in probe.into_iter().flatten().chain(&p.models) {
            if !m.trim().is_empty() && seen.insert(m) {
                out.push(UiModelOption {
                    spec: format!("{}:{m}", p.name),
                    provider: p.name.clone(),
                    model_id: m.clone(),
                    ready,
                    local,
                });
            }
        }
    }
    out
}

/// One credential at one endpoint. The wire codec is deliberately not part of the identity,
/// so `openai` and `openai-chat` are the same plan while `opencode` and `opencode-go` are not.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct Plan {
    pub id: String,
    base: String,
    credential: String,
    oauth: bool,
}

impl Plan {
    pub fn of(p: &ProviderConfig) -> Self {
        let base = normalize_base(&p.url);
        let oauth = p.name == "codex";
        let credential = if oauth || p.key_name.is_empty() { &p.name } else { &p.key_name }.clone();
        let session = p.session_header.as_deref().unwrap_or("").to_ascii_lowercase();
        let id = [base.as_str(), credential.as_str(), if oauth { "oauth" } else { "key" }, session.as_str()]
            .iter()
            .map(|s| format!("{}:{s}", s.len()))
            .collect();
        Self { id, base, credential, oauth }
    }

    /// Key used in `route_preferences.provider`; a provider name cannot start with a colon.
    pub fn preference_key(&self) -> String {
        format!(":plan:{}", self.id)
    }

    fn openai_key(&self) -> bool {
        !self.oauth && self.base == OPENAI_BASE
    }

    fn this_mac(&self, p: &ProviderConfig) -> bool {
        p.name == "mlx" && is_local_url(&p.url)
    }

    pub fn account(&self, p: &ProviderConfig) -> String {
        if self.base == OPENAI_BASE {
            "OpenAI".into()
        } else if self.base == OPENCODE_GO_BASE || self.base == OPENCODE_ZEN_BASE {
            "OpenCode".into()
        } else if self.base == NOUS_BASE {
            "Nous".into()
        } else if self.this_mac(p) {
            "This Mac".into()
        } else {
            p.name.clone()
        }
    }

    pub fn title(&self, p: &ProviderConfig) -> String {
        if self.oauth {
            "ChatGPT".into()
        } else if self.openai_key() {
            if self.credential == "openai" {
                "OpenAI API key".into()
            } else {
                format!("OpenAI API key · {}", self.credential)
            }
        } else if self.this_mac(p) {
            "This Mac".into()
        } else if self.base == OPENCODE_GO_BASE {
            "OpenCode Go".into()
        } else if self.base == OPENCODE_ZEN_BASE {
            "OpenCode Zen".into()
        } else if self.base == NOUS_BASE {
            "Nous".into()
        } else {
            p.name.clone()
        }
    }
}

fn normalize_base(raw: &str) -> String {
    let trimmed = raw.trim();
    match reqwest::Url::parse(trimmed) {
        Ok(url) if url.has_host() => {
            let port = url.port().map(|p| format!(":{p}")).unwrap_or_default();
            format!(
                "{}://{}{port}{}",
                url.scheme(),
                url.host_str().unwrap_or(""),
                url.path().trim_end_matches('/')
            )
        }
        _ => trimmed.trim_end_matches('/').to_string(),
    }
}

/// OpenAI's two shared daily complimentary-token groups for organizations that share data.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ComplimentaryPool {
    Standard,
    Small,
}

impl ComplimentaryPool {
    pub fn for_model(model: &str) -> Option<Self> {
        // Dated snapshots share a group with their undated alias.
        let b = model.as_bytes();
        let dated = b.len() > 11 && {
            let tail = &b[b.len() - 11..];
            tail.iter().enumerate().all(|(i, c)| match i {
                0 | 5 | 8 => *c == b'-',
                _ => c.is_ascii_digit(),
            })
        };
        let alias = if dated { &model[..model.len() - 11] } else { model };
        match alias {
            "gpt-5.6-sol" | "gpt-5.5" | "gpt-5.4" | "gpt-5.2" | "gpt-5.1" | "gpt-5.1-codex"
            | "gpt-5-codex" | "gpt-5" | "gpt-5-chat-latest" | "gpt-4.5-preview" | "gpt-4.1"
            | "gpt-4o" | "o3" | "o1-preview" | "o1" => Some(Self::Standard),
            "gpt-5.6-terra" | "gpt-5.6-luna" | "gpt-5.4-mini" | "gpt-5.4-nano"
            | "gpt-5.1-codex-mini" | "gpt-5-mini" | "gpt-5-nano" | "gpt-4.1-mini"
            | "gpt-4.1-nano" | "gpt-4o-mini" | "o4-mini" | "o1-mini" | "codex-mini-latest" => {
                Some(Self::Small)
            }
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Standard => "standard",
            Self::Small => "small",
        }
    }

    /// Daily cap for the `daily-tier` allowance setting (`lower` or `higher`).
    pub fn limit(self, tier: &str) -> Option<u64> {
        match (tier, self) {
            ("lower", Self::Standard) => Some(250_000),
            ("lower", Self::Small) => Some(2_500_000),
            ("higher", Self::Standard) => Some(1_000_000),
            ("higher", Self::Small) => Some(10_000_000),
            _ => None,
        }
    }
}

/// One usage window. The filled fraction is `used / limit`; `used` may exceed `limit`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, uniffi::Record)]
pub struct UiMeter {
    pub id: String,
    pub label: String,
    /// `provider` when the provider reported it, `arity` when counted locally (a lower bound).
    pub source: String,
    /// `percent`, `tokens` or `requests`.
    pub unit: String,
    pub used: u64,
    pub limit: u64,
    /// Known only for fixed windows; with `resets_at_ms` it places the pace tick.
    pub window_start_ms: Option<i64>,
    pub resets_at_ms: Option<i64>,
    pub observed_ms: Option<i64>,
}

/// One plan's way of reaching one model.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, uniffi::Record)]
pub struct UiPlanRoute {
    pub plan_id: String,
    pub preference_key: String,
    pub account: String,
    pub title: String,
    pub model_id: String,
    /// Wire endpoints in preference order; `spec` is the one a send would use.
    pub endpoints: Vec<UiModelOption>,
    pub spec: String,
    pub enabled: bool,
    pub ready: bool,
    pub oauth: bool,
    pub allowance: String,
    pub complimentary_pool: Option<String>,
    pub meters: Vec<UiMeter>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, uniffi::Record)]
pub struct UiModelRoutes {
    pub model_id: String,
    /// Enabled routes in preference order, then disabled ones.
    pub routes: Vec<UiPlanRoute>,
    /// Spec of the first enabled, ready route.
    pub preferred_spec: Option<String>,
    /// False when every route is a signed-out OAuth sign-in; the composer hides the model.
    pub pickable: bool,
}

pub struct Catalog<'a> {
    pub providers: &'a [ProviderConfig],
    pub models: &'a [UiModelOption],
    pub preferences: &'a [RoutePreference],
    pub allowances: &'a [AllowanceSetting],
    pub usage: &'a [DailyModelUsage],
    pub limits: &'a [(String, RateLimitRecord)],
    pub now_ms: i64,
}

impl Catalog<'_> {
    pub fn all(&self) -> Vec<UiModelRoutes> {
        let mut ids: Vec<&str> = self.models.iter().map(|m| m.model_id.as_str()).collect();
        ids.sort_unstable();
        ids.dedup();
        ids.into_iter().map(|id| self.model(id)).collect()
    }

    pub fn model(&self, model: &str) -> UiModelRoutes {
        let routes = self.routes(model);
        let preferred_spec = routes.iter().find(|r| r.enabled && r.ready).map(|r| r.spec.clone());
        let pickable = routes.iter().any(|r| r.ready || !r.oauth);
        UiModelRoutes { model_id: model.to_string(), routes, preferred_spec, pickable }
    }

    pub fn routes(&self, model: &str) -> Vec<UiPlanRoute> {
        let configs: HashMap<&str, &ProviderConfig> =
            self.providers.iter().map(|p| (p.name.as_str(), p)).collect();
        let mut prefs: HashMap<&str, (usize, bool)> = HashMap::new();
        for (rank, pref) in self.preferences.iter().filter(|p| p.model_id == model).enumerate() {
            prefs.entry(pref.provider.as_str()).or_insert((rank, pref.enabled));
        }
        let rank_of = |key: &str| prefs.get(key).map_or(usize::MAX, |p| p.0);

        let mut options: Vec<&UiModelOption> = self
            .models
            .iter()
            .filter(|m| m.model_id == model && configs.contains_key(m.provider.as_str()))
            .collect();
        options.sort_by(|a, b| {
            rank_of(&a.provider).cmp(&rank_of(&b.provider)).then_with(|| a.provider.cmp(&b.provider))
        });

        let mut groups: Vec<(Plan, Vec<&UiModelOption>)> = Vec::new();
        for option in options {
            let plan = Plan::of(configs[option.provider.as_str()]);
            match groups.iter_mut().find(|(p, _)| *p == plan) {
                Some((_, members)) => members.push(option),
                None => groups.push((plan, vec![option])),
            }
        }

        let mut ranked: Vec<(usize, UiPlanRoute)> = Vec::new();
        for (plan, endpoints) in groups {
            let key = plan.preference_key();
            let flag = |o: &UiModelOption| prefs.get(o.provider.as_str()).map(|p| p.1);
            // Earlier builds ranked and disabled individual wire endpoints; honor those rows.
            let flags: Vec<bool> = endpoints.iter().filter_map(|o| flag(o)).collect();
            let enabled = prefs
                .get(key.as_str())
                .map_or(flags.is_empty() || flags.contains(&true), |p| p.1);
            let rank = prefs.get(key.as_str()).map(|p| p.0).unwrap_or_else(|| {
                endpoints
                    .iter()
                    .filter(|o| flag(o) == Some(enabled))
                    .map(|o| rank_of(&o.provider))
                    .min()
                    .unwrap_or(usize::MAX)
            });
            let mut wires: Vec<UiModelOption> = Vec::with_capacity(endpoints.len());
            wires.extend(endpoints.iter().filter(|o| flag(o) != Some(false)).map(|o| (*o).clone()));
            wires.extend(endpoints.iter().filter(|o| flag(o) == Some(false)).map(|o| (*o).clone()));

            let first = configs[wires[0].provider.as_str()];
            let named = endpoints
                .iter()
                .map(|o| o.provider.as_str())
                .min()
                .and_then(|name| configs.get(name).copied())
                .unwrap_or(first);
            let selected = wires.iter().find(|o| o.ready).unwrap_or(&wires[0]);
            let pool = plan.openai_key().then(|| ComplimentaryPool::for_model(model)).flatten();

            ranked.push((
                rank,
                UiPlanRoute {
                    plan_id: plan.id.clone(),
                    preference_key: key,
                    account: plan.account(named),
                    title: plan.title(named),
                    model_id: model.to_string(),
                    spec: selected.spec.clone(),
                    enabled,
                    ready: wires.iter().any(|o| o.ready),
                    oauth: plan.oauth,
                    allowance: self.allowance_label(&plan, first, model, pool),
                    complimentary_pool: pool.map(|p| p.as_str().to_string()),
                    meters: self.meters(&plan, model, pool, &wires),
                    endpoints: wires,
                },
            ));
        }
        ranked.sort_by_key(|(rank, _)| *rank);
        let (on, off): (Vec<_>, Vec<_>) = ranked.into_iter().map(|(_, r)| r).partition(|r| r.enabled);
        on.into_iter().chain(off).collect()
    }

    fn allowance(&self, plan: &Plan, scope: &str) -> &str {
        self.allowances
            .iter()
            .find(|a| a.account == plan.id && a.scope == scope)
            .map_or("", |a| a.value.as_str())
    }

    fn allowance_label(
        &self,
        plan: &Plan,
        config: &ProviderConfig,
        model: &str,
        pool: Option<ComplimentaryPool>,
    ) -> String {
        let custom = self.allowance(plan, &format!("model/{model}"));
        if !custom.is_empty() {
            return custom.to_string();
        }
        let free = model.ends_with(":free") || model.ends_with("-free");
        let local = is_local_url(&config.url);
        let label = if plan.oauth {
            "ChatGPT subscription allowance"
        } else if plan.openai_key() {
            let tier = self.allowance(plan, "daily-tier");
            match pool {
                Some(pool) if pool.limit(tier).is_some() => "Daily complimentary tokens · eligible requests",
                Some(_) if tier != "paid" => "API billing · Daily allowance if enrolled",
                _ => "API billing",
            }
        } else if plan.this_mac(config) {
            "Local inference"
        } else if plan.base == NOUS_BASE {
            if model.ends_with(":free") { "Free model allowance" } else { "API credits" }
        } else if plan.base == OPENCODE_GO_BASE || plan.base == OPENCODE_ZEN_BASE {
            if free {
                "Free model allowance"
            } else if plan.base == OPENCODE_GO_BASE {
                "Go subscription allowance"
            } else {
                "Zen API credits"
            }
        } else if local {
            "Local endpoint"
        } else {
            "Allowance unreported"
        };
        label.to_string()
    }

    fn meters(
        &self,
        plan: &Plan,
        model: &str,
        pool: Option<ComplimentaryPool>,
        wires: &[UiModelOption],
    ) -> Vec<UiMeter> {
        let mut out = Vec::new();

        if let Some(pool) = pool
            && let Some(cap) = pool.limit(self.allowance(plan, "daily-tier"))
        {
            let members: HashSet<&str> = self
                .providers
                .iter()
                .filter(|p| Plan::of(p) == *plan)
                .map(|p| p.name.as_str())
                .collect();
            let used = self
                .usage
                .iter()
                .filter(|u| {
                    u.spec.split_once(':').is_some_and(|(provider, m)| {
                        members.contains(provider) && ComplimentaryPool::for_model(m) == Some(pool)
                    })
                })
                .map(|u| u.tokens)
                .sum();
            let midnight = self.now_ms.div_euclid(DAY_MS) * DAY_MS;
            out.push(UiMeter {
                id: format!("daily:{}", pool.as_str()),
                label: "Daily complimentary tokens".into(),
                source: "arity".into(),
                unit: "tokens".into(),
                used,
                limit: cap,
                window_start_ms: Some(midnight),
                resets_at_ms: Some(midnight + DAY_MS),
                observed_ms: None,
            });
        }

        let names: HashSet<&str> = wires.iter().map(|o| o.provider.as_str()).collect();
        let on_plan = |(_, r): &&(String, RateLimitRecord)| names.contains(r.provider.as_str());
        let own_windows: HashSet<&str> = self
            .limits
            .iter()
            .filter(on_plan)
            .filter(|(m, r)| m == model && r.limit_name.starts_with("plan:"))
            .map(|(_, r)| r.limit_name.as_str())
            .collect();
        // Both codecs, and other models in the same pool, can report one window; keep the newest.
        let mut latest: HashMap<&str, &RateLimitRecord> = HashMap::new();
        for (m, r) in self.limits.iter().filter(on_plan) {
            if m != model && !own_windows.contains(r.limit_name.as_str()) {
                continue;
            }
            let slot = latest.entry(r.limit_name.as_str()).or_insert(r);
            if r.observed_ms > slot.observed_ms {
                *slot = r;
            }
        }
        let mut observed: Vec<&RateLimitRecord> = latest.into_values().collect();
        observed.sort_by(|a, b| a.limit_name.cmp(&b.limit_name));
        for r in observed {
            let window = r.limit_name.strip_prefix("plan:");
            out.push(UiMeter {
                id: r.limit_name.clone(),
                label: match window {
                    Some(w) => w.replace(':', " · "),
                    None => format!("{} rate limit", r.limit_name),
                },
                source: "provider".into(),
                unit: if window.is_some() { "percent".into() } else { r.limit_name.clone() },
                used: r.limit_val - r.remaining.min(r.limit_val),
                limit: r.limit_val,
                window_start_ms: None,
                resets_at_ms: r
                    .reset_secs
                    .map(|s| r.observed_ms.saturating_add((s as i64).saturating_mul(1000))),
                observed_ms: Some(r.observed_ms),
            });
        }
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::types::WireCodec;

    fn provider(name: &str, url: &str, wire: WireCodec, key: &str, session: Option<&str>) -> ProviderConfig {
        ProviderConfig {
            name: name.into(),
            url: url.into(),
            wire,
            needs_key: true,
            key_name: key.into(),
            session_header: session.map(str::to_string),
            models: Vec::new(),
        }
    }

    fn providers() -> Vec<ProviderConfig> {
        vec![
            provider("openai", OPENAI_BASE, WireCodec::Responses, "openai", None),
            provider("openai-chat", "https://API.openai.com/v1/", WireCodec::ChatCompletions, "openai", None),
            provider("codex", OPENAI_BASE, WireCodec::Responses, "codex", None),
            provider("opencode", OPENCODE_ZEN_BASE, WireCodec::ChatCompletions, "opencode", None),
            provider("opencode-go", OPENCODE_GO_BASE, WireCodec::ChatCompletions, "opencode", Some("x-opencode-session")),
        ]
    }

    fn option(provider: &str, model: &str, ready: bool) -> UiModelOption {
        UiModelOption {
            spec: format!("{provider}:{model}"),
            provider: provider.into(),
            model_id: model.into(),
            ready,
            local: false,
        }
    }

    fn pref(model: &str, provider: &str, enabled: bool) -> RoutePreference {
        RoutePreference { model_id: model.into(), provider: provider.into(), enabled }
    }

    fn catalog<'a>(
        providers: &'a [ProviderConfig],
        models: &'a [UiModelOption],
        preferences: &'a [RoutePreference],
    ) -> Catalog<'a> {
        Catalog { providers, models, preferences, allowances: &[], usage: &[], limits: &[], now_ms: 0 }
    }

    #[test]
    fn codecs_share_a_plan_while_credentials_and_endpoints_do_not() {
        let providers = providers();
        let models = [
            option("openai", "gpt-4.1", true),
            option("openai-chat", "gpt-4.1", true),
            option("codex", "gpt-4.1", false),
            option("opencode", "gpt-4.1", true),
            option("opencode-go", "gpt-4.1", true),
        ];
        let routes = catalog(&providers, &models, &[]).routes("gpt-4.1");
        let titles: Vec<&str> = routes.iter().map(|r| r.title.as_str()).collect();
        assert_eq!(titles, ["ChatGPT", "OpenAI API key", "OpenCode Zen", "OpenCode Go"]);
        let api = &routes[1];
        assert_eq!(api.endpoints.len(), 2);
        assert_eq!((api.spec.as_str(), api.account.as_str()), ("openai:gpt-4.1", "OpenAI"));
        assert!(!routes[0].ready && routes[0].oauth);
        assert!(catalog(&providers, &models, &[]).model("gpt-4.1").pickable);
        let signed_out = [option("codex", "gpt-6.2-sol", false)];
        assert!(!catalog(&providers, &signed_out, &[]).model("gpt-6.2-sol").pickable);
    }

    #[test]
    fn local_endpoints_are_ready_only_after_answering_a_probe() {
        let mut mlx = provider("mlx", "http://127.0.0.1:8080/v1", WireCodec::ChatCompletions, "mlx", None);
        mlx.needs_key = false;
        mlx.models = vec!["configured".into()];
        let dir = std::env::temp_dir();
        let ready = |probes: &LocalProbes| -> Vec<(String, bool)> {
            configured_models(&dir, std::slice::from_ref(&mlx), probes).into_iter().map(|m| (m.spec, m.ready)).collect()
        };
        assert_eq!(ready(&LocalProbes::new()), [("mlx:configured".to_string(), false)]);
        assert_eq!(ready(&LocalProbes::from([("mlx".into(), None)])), [("mlx:configured".to_string(), false)]);
        let live = LocalProbes::from([("mlx".into(), Some(vec!["live".into(), "configured".into()]))]);
        assert_eq!(ready(&live), [("mlx:live".to_string(), true), ("mlx:configured".to_string(), true)]);
    }

    #[test]
    fn plan_order_wire_choice_and_opt_out_follow_preferences() {
        let providers = providers();
        let models = [
            option("openai", "gpt-4.1", true),
            option("openai-chat", "gpt-4.1", true),
            option("codex", "gpt-4.1", true),
            option("opencode", "gpt-4.1", true),
        ];
        let zen = Plan::of(&providers[3]).preference_key();
        let chatgpt = Plan::of(&providers[2]).preference_key();
        let prefs = [
            pref("gpt-4.1", &chatgpt, false),
            pref("gpt-4.1", &zen, true),
            pref("gpt-4.1", "openai-chat", true),
            pref("gpt-4.1", "openai", true),
            pref("other", "openai", false),
        ];
        let entry = catalog(&providers, &models, &prefs).model("gpt-4.1");
        let titles: Vec<&str> = entry.routes.iter().map(|r| r.title.as_str()).collect();
        assert_eq!(titles, ["OpenCode Zen", "OpenAI API key", "ChatGPT"]);
        assert_eq!(entry.routes[1].spec, "openai-chat:gpt-4.1");
        assert!(!entry.routes[2].enabled);
        assert_eq!(entry.preferred_spec.as_deref(), Some("opencode:gpt-4.1"));

        // A legacy per-wire opt-out disables the plan only when every wire is off.
        let legacy = [pref("gpt-4.1", "openai", false)];
        let routes = catalog(&providers, &models, &legacy).routes("gpt-4.1");
        let api = routes.iter().find(|r| r.title == "OpenAI API key").unwrap();
        assert!(!api.enabled);
        let legacy = [pref("gpt-4.1", "openai", false), pref("gpt-4.1", "openai-chat", true)];
        let routes = catalog(&providers, &models, &legacy).routes("gpt-4.1");
        let api = routes.iter().find(|r| r.title == "OpenAI API key").unwrap();
        assert!(api.enabled);
        assert_eq!(api.spec, "openai-chat:gpt-4.1");
    }

    #[test]
    fn daily_meter_sums_the_pool_across_codecs_and_fixes_the_utc_window() {
        let providers = providers();
        let models = [option("openai", "gpt-4.1", true), option("codex", "gpt-4.1", true)];
        let plan = Plan::of(&providers[0]);
        let allowances = [AllowanceSetting { account: plan.id.clone(), scope: "daily-tier".into(), value: "lower".into() }];
        let usage = [
            DailyModelUsage { spec: "openai:gpt-4.1".into(), tokens: 100 },
            DailyModelUsage { spec: "openai-chat:gpt-4o-2024-08-06".into(), tokens: 20 },
            DailyModelUsage { spec: "openai:gpt-4.1-mini".into(), tokens: 7 },
            DailyModelUsage { spec: "codex:gpt-4.1".into(), tokens: 9 },
            DailyModelUsage { spec: "opencode:gpt-4.1".into(), tokens: 5 },
        ];
        let now_ms = 3 * DAY_MS + 5;
        let cat = Catalog { providers: &providers, models: &models, preferences: &[], allowances: &allowances, usage: &usage, limits: &[], now_ms };
        let routes = cat.routes("gpt-4.1");
        let api = routes.iter().find(|r| r.title == "OpenAI API key").unwrap();
        assert_eq!(api.complimentary_pool.as_deref(), Some("standard"));
        assert_eq!(api.allowance, "Daily complimentary tokens · eligible requests");
        let meter = &api.meters[0];
        assert_eq!((meter.used, meter.limit, meter.source.as_str()), (120, 250_000, "arity"));
        assert_eq!((meter.window_start_ms, meter.resets_at_ms), (Some(3 * DAY_MS), Some(4 * DAY_MS)));
        let chatgpt = routes.iter().find(|r| r.oauth).unwrap();
        assert!(chatgpt.meters.is_empty() && chatgpt.complimentary_pool.is_none());
    }

    #[test]
    fn observed_meters_keep_the_newest_report_and_share_only_plan_windows() {
        let providers = providers();
        let models = [option("openai", "gpt-4.1", true), option("openai-chat", "gpt-4.1", true)];
        let limit = |provider: &str, name: &str, remaining, observed_ms| RateLimitRecord {
            provider: provider.into(),
            limit_name: name.into(),
            limit_val: 100,
            remaining,
            reset_secs: Some(60),
            observed_ms,
        };
        let limits = [
            ("gpt-4.1".to_string(), limit("openai", "requests", 90, 1_000)),
            ("gpt-4.1".to_string(), limit("openai-chat", "requests", 40, 2_000)),
            ("gpt-4.1".to_string(), limit("openai", "plan:codex:primary", 80, 1_000)),
            ("o3".to_string(), limit("openai", "plan:codex:primary", 10, 3_000)),
            ("o3".to_string(), limit("openai", "tokens", 1, 3_000)),
            ("gpt-4.1".to_string(), limit("opencode", "requests", 0, 9_000)),
        ];
        let cat = Catalog { providers: &providers, models: &models, preferences: &[], allowances: &[], usage: &[], limits: &limits, now_ms: 0 };
        let meters = &cat.routes("gpt-4.1")[0].meters;
        let seen: Vec<(&str, u64, &str)> = meters.iter().map(|m| (m.id.as_str(), m.used, m.unit.as_str())).collect();
        assert_eq!(seen, [("plan:codex:primary", 90, "percent"), ("requests", 60, "requests")]);
        assert_eq!(meters[1].resets_at_ms, Some(62_000));
    }

    #[test]
    fn dated_snapshots_join_their_alias_pool() {
        assert_eq!(ComplimentaryPool::for_model("gpt-4o-2024-08-06"), Some(ComplimentaryPool::Standard));
        assert_eq!(ComplimentaryPool::for_model("gpt-5-mini-2025-08-07"), Some(ComplimentaryPool::Small));
        assert_eq!(ComplimentaryPool::for_model("Hermes-4-70B"), None);
        assert_eq!(ComplimentaryPool::Small.limit("higher"), Some(10_000_000));
        assert_eq!(ComplimentaryPool::Small.limit("paid"), None);
    }
}
