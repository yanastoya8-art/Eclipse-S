import type { VercelRequest, VercelResponse } from "@vercel/node";

const MAX_PARAMS_BYTES = 5_000;
const MAX_RESPONSE_BYTES = 8 * 1024 * 1024;
const UPSTREAM_TIMEOUT_MS = 8_000;
const ALLOWED_QUERY_KEYS = new Set([
  "language", "page", "query", "sort_by", "include_adult", "include_video",
  "with_genres", "without_genres", "with_keywords", "without_keywords",
  "primary_release_year", "first_air_date_year", "year", "vote_average.gte",
  "vote_average.lte", "vote_count.gte", "vote_count.lte", "with_origin_country",
  "with_original_language", "region", "append_to_response", "external_source",
  "include_image_language", "include_video_language", "include_null_first_air_dates",
  "release_date.gte", "release_date.lte", "first_air_date.gte", "first_air_date.lte",
  "with_runtime.gte", "with_runtime.lte", "with_watch_providers", "watch_region",
  "certification_country", "certification.lte", "certification", "timezone",
  "air_date.gte", "air_date.lte", "with_status", "with_type", "screened_theatrically",
]);

function first(value: string | string[] | undefined): string | undefined {
  return Array.isArray(value) ? value[0] : value;
}

function fail(res: VercelResponse, status: number, error: string) {
  res.setHeader("Cache-Control", "no-store, private");
  res.setHeader("X-Content-Type-Options", "nosniff");
  return res.status(status).json({ error });
}

function isAllowedPath(path: string): boolean {
  if (!path.startsWith("/3/") || path.includes("..") || path.includes("\\") || path.includes("?")) return false;
  return /^\/3\/(?:discover\/(?:movie|tv)|search\/(?:multi|movie|tv)|trending\/(?:movie|tv|all)\/(?:day|week)|movie\/[1-9]\d*(?:\/(?:external_ids|alternative_titles|release_dates|credits|images|videos|keywords|recommendations|similar))?|tv\/[1-9]\d*(?:\/(?:external_ids|alternative_titles|content_ratings|credits|images|videos|keywords|recommendations|similar|season\/[1-9]\d*(?:\/episode\/[1-9]\d*)?))?|find\/tt\d+|keyword\/[1-9]\d+|genre\/(?:movie|tv)\/list)$/.test(path);
}

function parseParams(raw: string | undefined): Array<[string, string]> | null {
  if (!raw) return [];
  if (Buffer.byteLength(raw, "utf8") > MAX_PARAMS_BYTES) return null;
  try {
    const value: unknown = JSON.parse(raw);
    if (!value || typeof value !== "object" || Array.isArray(value)) return null;
    const entries = Object.entries(value as Record<string, unknown>);
    const pairs: Array<[string, string]> = [];
    for (const [key, rawValue] of entries) {
      if (!ALLOWED_QUERY_KEYS.has(key)) return null;
      const values = Array.isArray(rawValue) ? rawValue : [rawValue];
      if (values.length > 8) return null;
      for (const item of values) {
        if (typeof item !== "string" || item.length > 500) return null;
        pairs.push([key, item]);
      }
    }
    return pairs;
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

  const path = first(req.query.path);
  const rawParams = first(req.query.params);
  const apiKeyHeader = req.headers["x-tmdb-api-key"];
  // Prefer the server-side Vercel secret so the iOS app never needs to ship
  // or persist a TMDB credential. Keep the header as a compatibility fallback.
  const apiKey = process.env.TMDB_API_KEY?.trim()
    || (Array.isArray(apiKeyHeader) ? apiKeyHeader[0] : apiKeyHeader)?.trim();
  if (!path || !isAllowedPath(path)) return fail(res, 400, "invalid_tmdb_path");
  if (!apiKey || apiKey.length > 256 || /[\r\n]/.test(apiKey)) return fail(res, 401, "tmdb_key_required");

  const params = parseParams(rawParams);
  if (params === null) return fail(res, 400, "invalid_tmdb_parameters");
  const page = params.find(([key]) => key === "page")?.[1];
  if (page && (!/^\d+$/.test(page) || Number(page) < 1 || Number(page) > 10_000)) {
    return fail(res, 400, "invalid_page");
  }

  try {
    const upstreamURL = new URL("https://api.themoviedb.org" + path);
    upstreamURL.searchParams.set("api_key", apiKey);
    for (const [key, value] of params) upstreamURL.searchParams.append(key, value);

    const upstream = await fetch(upstreamURL, {
      method: "GET",
      headers: { "Accept": "application/json" },
      signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    });
    const body = await upstream.text();
    if (Buffer.byteLength(body, "utf8") > MAX_RESPONSE_BYTES) {
      return fail(res, 502, "tmdb_response_too_large");
    }
    if (!upstream.ok) {
      return fail(res, upstream.status === 401 || upstream.status === 403 ? 502 : upstream.status,
        "tmdb_upstream_error");
    }

    let payload: unknown;
    try { payload = JSON.parse(body); }
    catch { return fail(res, 502, "invalid_tmdb_response"); }

    // Public catalogue and metadata responses are identical across users.
    // The API key is deliberately excluded from the URL/cache key.
    res.setHeader("Cache-Control", "public, s-maxage=300, stale-while-revalidate=900");
    res.setHeader("Vercel-CDN-Cache-Control", "public, max-age=300, stale-while-revalidate=900");
    res.setHeader("Vercel-Cache-Tag", "eclipse-tmdb-catalogue");
    res.setHeader("Content-Type", "application/json; charset=utf-8");
    res.setHeader("X-Eclipse-Catalog-Cache", "cdn-5m");
    return res.status(200).send(payload);
  } catch (error) {
    const timedOut = error instanceof Error && error.name === "TimeoutError";
    return fail(res, timedOut ? 504 : 502, timedOut ? "tmdb_timeout" : "tmdb_unavailable");
  }
}
