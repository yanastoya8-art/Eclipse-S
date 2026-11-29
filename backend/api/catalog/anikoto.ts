import type { VercelRequest, VercelResponse } from "@vercel/node";

const MAX_HTML_BYTES = 3 * 1024 * 1024;
const UPSTREAM_TIMEOUT_MS = 8_000;
const ALLOWED_QUERY_KEYS = new Set([
  "keyword", "language[]", "page", "year[]", "genre[]", "rating[]", "sort",
]);

function first(value: string | string[] | undefined): string | undefined {
  return Array.isArray(value) ? value[0] : value;
}

function fail(res: VercelResponse, status: number, error: string) {
  res.setHeader("Cache-Control", "no-store, private");
  res.setHeader("X-Content-Type-Options", "nosniff");
  return res.status(status).json({ error });
}

function isAllowedCatalogueURL(raw: string): URL | null {
  if (raw.length > 4_096) return null;
  try {
    const url = new URL(raw);
    const host = url.hostname.toLowerCase();
    if (url.protocol !== "https:" || !["anikoto.cz", "www.anikoto.cz"].includes(host) ||
        url.username || url.password || (url.port && url.port !== "443")) return null;
    const isCataloguePage = ["/filter", "/latest-updated"].includes(url.pathname);
    const isDescriptiveDetailPage = /^\/watch\/[^/]+\/ep-\d+$/i.test(url.pathname);
    if (!isCataloguePage && !isDescriptiveDetailPage) return null;
    if (isDescriptiveDetailPage && url.searchParams.size > 0) return null;
    if ([...url.searchParams.keys()].some((key) => !ALLOWED_QUERY_KEYS.has(key))) return null;
    if (url.searchParams.getAll("page").length > 1) return null;
    const page = Number(url.searchParams.get("page") || "1");
    if (!Number.isInteger(page) || page < 1 || page > 10_000) return null;
    if (url.searchParams.getAll("year[]").length > 20 ||
        url.searchParams.getAll("genre[]").length > 30 ||
        url.searchParams.getAll("rating[]").length > 8) return null;
    for (const year of url.searchParams.getAll("year[]")) {
      if (!/^\d{4}$/.test(year)) return null;
    }
    for (const genre of url.searchParams.getAll("genre[]")) {
      if (!/^[a-z0-9-]{1,48}$/i.test(genre)) return null;
    }
    for (const rating of url.searchParams.getAll("rating[]")) {
      if (!["g", "pg", "pg_13", "r", "r+", "rx"].includes(rating.toLowerCase())) return null;
    }
    const keyword = url.searchParams.get("keyword");
    if (keyword && keyword.length > 160) return null;
    return url;
  } catch {
    return null;
  }
}

export default async function handler(req: VercelRequest, res: VercelResponse) {
  res.setHeader("X-Content-Type-Options", "nosniff");
  if (req.method !== "GET") {
    res.setHeader("Allow", "GET");
    return fail(res, 405, "method_not_allowed");
  }

  const rawURL = first(req.query.url);
  const target = rawURL ? isAllowedCatalogueURL(rawURL) : null;
  if (!target) return fail(res, 400, "invalid_catalogue_request");

  try {
    // Follow only a small number of redirects that remain on the same
    // approved provider host. Do not turn this catalogue proxy into a general
    // URL fetcher through an upstream redirect.
    let upstreamURL = target;
    let upstream: Response | undefined;
    for (let redirectCount = 0; redirectCount <= 3; redirectCount += 1) {
      upstream = await fetch(upstreamURL, {
        method: "GET",
        headers: {
          "Accept": "text/html,application/xhtml+xml",
          "User-Agent": "EclipseCatalogue/1.0",
        },
        redirect: "manual",
        signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
      });
      if (![301, 302, 303, 307, 308].includes(upstream.status)) break;
      const location = upstream.headers.get("location");
      if (!location || redirectCount === 3) {
        return fail(res, 502, "catalogue_redirect_limit");
      }
      const nextURL = new URL(location, upstreamURL);
      if (nextURL.protocol !== "https:" ||
          !["anikoto.cz", "www.anikoto.cz"].includes(nextURL.hostname.toLowerCase()) ||
          nextURL.username || nextURL.password) {
        return fail(res, 502, "catalogue_redirect_rejected");
      }
      upstreamURL = nextURL;
    }
    if (!upstream || !upstream.ok) {
      const status = upstream?.status ?? 502;
      return fail(res, status === 403 || status === 429 ? 503 : 502,
        status === 403 || status === 429 ? "catalogue_provider_unavailable" : "catalogue_upstream_error");
    }
    const html = await upstream.text();
    if (Buffer.byteLength(html, "utf8") > MAX_HTML_BYTES) {
      return fail(res, 502, "catalogue_response_too_large");
    }
    // Never attempt to solve or evade a site challenge. A challenge page is a
    // provider outage and the app can use its existing permitted fallbacks.
    if (/anubis_challenge|captcha|cf-chl-|just a moment/i.test(html)) {
      return fail(res, 503, "catalogue_verification_required");
    }

    res.setHeader("Cache-Control", "public, s-maxage=180, stale-while-revalidate=600");
    res.setHeader("Vercel-CDN-Cache-Control", "public, max-age=180, stale-while-revalidate=600");
    res.setHeader("Vercel-Cache-Tag", "eclipse-anikoto-catalogue");
    res.setHeader("Content-Type", "text/html; charset=utf-8");
    res.setHeader("X-Eclipse-Catalog-Cache", "cdn-3m");
    return res.status(200).send(html);
  } catch (error) {
    const timedOut = error instanceof Error && error.name === "TimeoutError";
    return fail(res, timedOut ? 504 : 502, timedOut ? "catalogue_timeout" : "catalogue_unavailable");
  }
}
