/* Fincept Cloud Host — shared portal logic (audit L-2 + performance/efficiency upgrades).
 *
 * ONE implementation used by index.html, avatar-ops/index.html and
 * nifty-analyzer/index.html.
 *
 * Security model (audit C2, H-8, M-4, M-5, H-6):
 * - Endpoint resolution sources: GitHub Contents API (when not rate-limited),
 *   raw.githubusercontent (cache-busted), and local ./endpoints.json.
 *   ntfy is NEVER used to resolve endpoints (audit C2); GitHub is truth.
 * - Every URL is validated against an allowlist before ANY use
 *   (https: only, hostname *.trycloudflare.com OR configured domain OR localhost).
 * - Freshness: pickFreshestEndpoint prefers newest valid updated_at across
 *   sources racing in parallel; updated_at older than STALE_MS renders a
 *   STALE warning.
 * - no-cors opaque responses mean "unknown", NEVER "online".
 * - Callers render endpoint data with textContent / validated href only.
 */
(function (global) {
  "use strict";

  var STALE_MS = 10 * 60 * 1000; // 10 minutes
  var ENDPOINTS_CACHE_KEY = "cloudhost_endpoints_cache_v1";
  var CONFIGURED_DOMAIN = (global.PORTAL_CONFIGURED_DOMAIN || "").toLowerCase();

  var GITHUB_ENDPOINTS_CONTENTS_URL =
    "https://api.github.com/repos/Mayank9644/cloud-portal/contents/endpoints.json?ref=endpoints";
  var GITHUB_MAIN_CONTENTS_URL =
    "https://api.github.com/repos/Mayank9644/cloud-portal/contents/endpoints.json";
  var RAW_ENDPOINTS_URL =
    "https://raw.githubusercontent.com/Mayank9644/cloud-portal/endpoints/endpoints.json";
  var RAW_MAIN_URL =
    "https://raw.githubusercontent.com/Mayank9644/cloud-portal/main/endpoints.json";

  // Back off GitHub REST API when unauthenticated quota (60/hr) is depleted.
  var githubApiBlockedUntil = 0;

  /* UTF-8-safe base64 decode (audit L-1: no escape()/unescape()). */
  function decodeBase64Utf8(b64) {
    var clean = String(b64).replace(/\s/g, "");
    var binary = atob(clean);
    var bytes = new Uint8Array(binary.length);
    for (var i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
    return new TextDecoder("utf-8").decode(bytes);
  }

  function isAllowedUrl(value) {
    if (!value || typeof value !== "string") return false;
    var u;
    try {
      u = new URL(value);
    } catch (e) {
      return false;
    }
    var host = u.hostname.toLowerCase();
    if (host === "localhost" || host === "127.0.0.1") {
      return u.protocol === "http:" || u.protocol === "https:";
    }
    if (host.endsWith(".trycloudflare.com")) return u.protocol === "https:";
    if (CONFIGURED_DOMAIN && (host === CONFIGURED_DOMAIN || host.endsWith("." + CONFIGURED_DOMAIN))) {
      return u.protocol === "https:";
    }
    return false;
  }

  function validateEndpointData(data) {
    if (!data || typeof data !== "object") return null;
    var out = {};
    if (isAllowedUrl(data.avatar_ops_url)) out.avatar_ops_url = data.avatar_ops_url;
    if (isAllowedUrl(data.nifty_analyzer_url)) out.nifty_analyzer_url = data.nifty_analyzer_url;
    if (isAllowedUrl(data.host_daemon_url)) out.host_daemon_url = data.host_daemon_url;
    if (typeof data.host === "string") out.host = data.host;
    if (typeof data.updated_at === "string") out.updated_at = data.updated_at;
    if (data.vitals && typeof data.vitals === "object") out.vitals = data.vitals;
    if (typeof data._source === "string") out._source = data._source;
    if (!out.avatar_ops_url && !out.nifty_analyzer_url) return null;
    return out;
  }

  /* Parse "2026-10-19 20:49:28 IST" and ISO strings alike. Returns ms or NaN. */
  function parseUpdatedAt(value) {
    if (!value) return NaN;
    var s = String(value).trim();
    var iso = s.replace(" IST", "+05:30").replace(" ", "T");
    var t = Date.parse(iso);
    if (!isNaN(t)) return t;
    return Date.parse(s);
  }

  function isStale(data, nowMs) {
    var t = parseUpdatedAt(data && data.updated_at);
    if (isNaN(t)) return true; // unknown freshness = do not trust as live
    var now = typeof nowMs === "number" ? nowMs : Date.now();
    return now - t > STALE_MS;
  }

  /* Pick the freshest validated payload across multiple resolution candidates. */
  function pickFreshestEndpoint(candidates) {
    if (!Array.isArray(candidates)) return null;
    var best = null;
    var bestTs = -Infinity;
    for (var i = 0; i < candidates.length; i++) {
      var clean = validateEndpointData(candidates[i]);
      if (!clean) continue;
      var ts = parseUpdatedAt(clean.updated_at);
      var score = isNaN(ts) ? 0 : ts;
      if (!best || score > bestTs) {
        best = clean;
        bestTs = score;
      }
    }
    return best;
  }

  function getCachedEndpoints() {
    try {
      if (typeof window === "undefined" || !window.localStorage) return null;
      var raw = window.localStorage.getItem(ENDPOINTS_CACHE_KEY);
      if (!raw) return null;
      return validateEndpointData(JSON.parse(raw));
    } catch (e) {
      return null;
    }
  }

  function saveCachedEndpoints(data) {
    try {
      if (typeof window === "undefined" || !window.localStorage || !data) return;
      window.localStorage.setItem(ENDPOINTS_CACHE_KEY, JSON.stringify(data));
    } catch (e) { /* ignore quota/private-mode errors */ }
  }

  async function fetchWithTimeout(url, options, timeoutMs) {
    var ctrl = new AbortController();
    var opts = Object.assign({ cache: "no-store", signal: ctrl.signal }, options || {});
    var timer = setTimeout(function () { ctrl.abort(); }, timeoutMs || 5000);
    try {
      return await fetch(url, opts);
    } finally {
      clearTimeout(timer);
    }
  }

  async function fetchGithubContentsEndpoint(url, label) {
    if (Date.now() < githubApiBlockedUntil) return null;
    var res = await fetchWithTimeout(url || GITHUB_ENDPOINTS_CONTENTS_URL, {}, 4500);
    if (res.status === 403 || res.status === 429) {
      var resetHeader = Number(res.headers && res.headers.get && res.headers.get("X-RateLimit-Reset"));
      githubApiBlockedUntil = (resetHeader && !isNaN(resetHeader))
        ? resetHeader * 1000
        : Date.now() + 5 * 60 * 1000;
      return null;
    }
    if (!res.ok) return null;
    if (res.headers && res.headers.get && res.headers.get("X-RateLimit-Remaining") === "0") {
      var resetAt = Number(res.headers.get("X-RateLimit-Reset"));
      githubApiBlockedUntil = (resetAt && !isNaN(resetAt)) ? resetAt * 1000 : Date.now() + 5 * 60 * 1000;
    }
    var g = await res.json();
    if (!g || !g.content) return null;
    var parsed = validateEndpointData(JSON.parse(decodeBase64Utf8(g.content)));
    if (parsed && label) parsed._source = label;
    return parsed;
  }

  async function fetchJsonCandidate(url, timeoutMs, label) {
    var res = await fetchWithTimeout(url, {}, timeoutMs || 4500);
    if (!res.ok) return null;
    var parsed = validateEndpointData(await res.json());
    if (parsed && label) parsed._source = label;
    return parsed;
  }

  /* Parallel resolution: race local JSON, orphan endpoints branch (Contents API + raw CDN),
   * main fallback, and cached host daemon concurrently, selecting the freshest timestamp. */
  async function resolveEndpoints(localPath) {
    var bucket = Math.floor(Date.now() / 5000);
    var localTarget = (localPath || "./endpoints.json") + "?t=" + bucket;
    var rawEpTarget = RAW_ENDPOINTS_URL + "?t=" + bucket;
    var rawMainTarget = RAW_MAIN_URL + "?t=" + bucket;

    var tasks = [
      fetchJsonCandidate(localTarget, 3500, "pages-local"),
      fetchJsonCandidate(rawEpTarget, 4500, "raw-endpoints"),
      fetchGithubContentsEndpoint(GITHUB_ENDPOINTS_CONTENTS_URL, "github-api-endpoints"),
      fetchJsonCandidate(rawMainTarget, 4500, "raw-main"),
      fetchGithubContentsEndpoint(GITHUB_MAIN_CONTENTS_URL, "github-api-main"),
    ];
    var cached = getCachedEndpoints();
    if (cached && isAllowedUrl(cached.host_daemon_url)) {
      tasks.push(fetchJsonCandidate(cached.host_daemon_url + "/api/host/endpoints", 3500, "phone-daemon"));
    }

    var results = await Promise.allSettled(tasks);

    var valid = [];
    for (var i = 0; i < results.length; i++) {
      if (results[i].status === "fulfilled" && results[i].value) {
        valid.push(results[i].value);
      }
    }
    var freshest = pickFreshestEndpoint(valid);
    if (freshest) {
      saveCachedEndpoints(freshest);
      return freshest;
    }
    return null;
  }

  /* Probe a tunnel URL and measure round-trip latency.
   * Returns { status: "online" | "unknown" | "offline", latencyMs: number | null }. */
  async function probeEndpoint(url, timeoutMs) {
    if (!isAllowedUrl(url)) return { status: "offline", latencyMs: null };
    var limit = timeoutMs || 6000;
    var start = (global.performance && typeof global.performance.now === "function")
      ? global.performance.now() : Date.now();
    var elapsed = function () {
      var end = (global.performance && typeof global.performance.now === "function")
        ? global.performance.now() : Date.now();
      return Math.max(1, Math.round(end - start));
    };
    try {
      var res = await fetchWithTimeout(url, {}, limit);
      if (res.type === "opaque") return { status: "unknown", latencyMs: elapsed() };
      return { status: (res.ok || res.status === 401) ? "online" : "offline", latencyMs: elapsed() };
    } catch (e) {
      try {
        var r2 = await fetchWithTimeout(url, { mode: "no-cors" }, Math.min(4000, limit));
        if (r2 && r2.type === "opaque") return { status: "unknown", latencyMs: elapsed() };
        return { status: "unknown", latencyMs: elapsed() };
      } catch (e2) {
        return { status: "offline", latencyMs: null };
      }
    }
  }

  async function checkTunnelHealth(url, timeoutMs) {
    var res = await probeEndpoint(url, timeoutMs);
    return res.status;
  }

  /* Shared launcher for avatar-ops/index.html & nifty-analyzer/index.html. */
  function bootRedirector(cfg) {
    var doc = global.document;
    if (!doc) return;
    var attempts = 0;
    var timerId = null;

    function setStatus(text) {
      var el = doc.getElementById(cfg.statusId || "statusMsg");
      if (el) el.textContent = text;
    }
    function setDotColor(color) {
      var dot = doc.getElementById(cfg.dotId || "hostDot");
      if (dot) dot.style.background = color;
    }

    async function runProbe() {
      if (timerId) { clearTimeout(timerId); timerId = null; }
      attempts += 1;
      var suffix = cfg.healthSuffix || "/";
      var cached = attempts === 1 ? getCachedEndpoints() : null;
      var speculativeProbe = null;
      if (cached && cached[cfg.serviceKey]) {
        var cachedUrl = cached[cfg.serviceKey];
        var rowC = doc.getElementById(cfg.rowId || "actionButtons");
        var bypC = doc.getElementById(cfg.bypassId || "btnBypass");
        if (rowC && bypC) {
          bypC.href = cachedUrl;
          rowC.style.display = "flex";
        }
        speculativeProbe = probeEndpoint(cachedUrl + suffix, 3500);
      }
      var data = await resolveEndpoints(cfg.endpointsPath || "../endpoints.json");
      if (!data || !data[cfg.serviceKey]) {
        setDotColor("#ef4444");
        setStatus("No validated endpoint yet — retrying… (attempt " + attempts + ")");
        return scheduleNext();
      }
      var targetUrl = data[cfg.serviceKey];
      var isFresh = !isStale(data);
      if (!isFresh) {
        setDotColor("#f59e0b");
        setStatus("Verifying live host connection…");
      }
      var hostEl = doc.getElementById(cfg.hostId || "hostLabel");
      if (hostEl && data.host) hostEl.textContent = data.host;
      var row = doc.getElementById(cfg.rowId || "actionButtons");
      var bypass = doc.getElementById(cfg.bypassId || "btnBypass");
      if (row && bypass) {
        bypass.href = targetUrl;
        row.style.display = "flex";
      }
      var probe = (speculativeProbe && cached && cached[cfg.serviceKey] === targetUrl)
        ? await speculativeProbe
        : await probeEndpoint(targetUrl + suffix, 4500);
      if (probe.status === "online" || (probe.status === "unknown" && isFresh)) {
        setDotColor("#10b981");
        setStatus("Tunnel healthy (" + probe.latencyMs + "ms) — connecting…");
        global.location.replace(targetUrl);
        return;
      }
      if (probe.status === "unknown") {
        setDotColor("#f59e0b");
        if (bypass) bypass.textContent = "Edge Connected — Open Tool Now →";
        setStatus("Edge responded (CORS blocked) — tap Launch above or auto-retrying (attempt " + attempts + ")");
      } else {
        setDotColor("#ef4444");
        setStatus("Tool is starting or unreachable — retrying… (attempt " + attempts + ")");
      }
      scheduleNext();
    }

    function scheduleNext() {
      var delay = Math.min(12000, Math.round(1500 * Math.pow(1.7, Math.min(attempts - 1, 4))));
      timerId = setTimeout(runProbe, delay);
    }

    var retryBtn = doc.getElementById(cfg.retryBtnId || "btnRetry");
    if (retryBtn) {
      retryBtn.addEventListener("click", function () { runProbe(); });
    }
    doc.addEventListener("visibilitychange", function () {
      if (!doc.hidden && timerId) { runProbe(); }
    });
    runProbe();
  }

  var api = {
    STALE_MS: STALE_MS,
    GITHUB_ENDPOINTS_CONTENTS_URL: GITHUB_ENDPOINTS_CONTENTS_URL,
    RAW_ENDPOINTS_URL: RAW_ENDPOINTS_URL,
    decodeBase64Utf8: decodeBase64Utf8,
    isAllowedUrl: isAllowedUrl,
    validateEndpointData: validateEndpointData,
    parseUpdatedAt: parseUpdatedAt,
    isStale: isStale,
    pickFreshestEndpoint: pickFreshestEndpoint,
    getCachedEndpoints: getCachedEndpoints,
    resolveEndpoints: resolveEndpoints,
    probeEndpoint: probeEndpoint,
    checkTunnelHealth: checkTunnelHealth,
    bootRedirector: bootRedirector,
  };

  if (typeof module !== "undefined" && module.exports) module.exports = api;
  global.PortalCommon = api;
})(typeof window !== "undefined" ? window : globalThis);
