import type { VercelRequest, VercelResponse } from "@vercel/node";

const BASE = "https://api.mdblist.com/catalog";
const ALLOWED_TYPES = new Set(["show", "movie"]);
const ALLOWED_SORTS = new Set([
  "score", "score_average", "released", "releasedigital", "imdbrating",
  "imdbvotes", "imdbpopular", "tmdbpopular", "metacritic", "rtomatoes",
  "rtaudience", "letterrating", "title",
]);

function first(value: string | string[] | undefined): string | undefined {
  return Array.isArray(value) ? value[0] : value;
}

function integer(value: string | undefined, min: number, max: number): number | undefined | null {
  if (value === undefined) return undefined;
  if (!/^\d+$/.test(value)) return null;
  const parsed = Number(value);
  return Number.isSafeInteger(parsed) && parsed >= min && parsed <= max ? parsed : null;
}

function date(value: string | undefined): boolean {
  return value === undefined || /^\d{4}-\d{2}-\d{2}$/.test(value);
}

function fail(res: VercelResponse, status: number, error: string) {
  res.setHeader("Cache-Control", "no-store, private");
  res.setHeader("X-Content-Type-Options", "nosniff");
  return res.status(status).json({ error });
}

export default async function handler(req: VercelRequest, res: VercelResponse) {
  res.setHeader("X-Content-Type-Options", "nosniff");
  if (req.method !== "GET") {
    res.setHeader("Allow", "GET");
    return fail(res, 405, "method_not_allowed");
  }

  const apiKey = process.env.MDBLIST_API_KEY?.trim();
  if (!apiKey) return fail(res, 503, "mdblist_api_key_missing");

  const type = first(req.query.type) || "show";
  const language = first(req.query.language) || "en";
  const limitValue = integer(first(req.query.limit), 1, 100);
  const limit = limitValue ?? 100;
  const yearMin = integer(first(req.query.year_min), 1888, 2100);
  const yearMax = integer(first(req.query.year_max), 1888, 2100);
  const runtimeMin = integer(first(req.query.runtime_min), 1, 1000);
  const runtimeMax = integer(first(req.query.runtime_max), 1, 1000);
  const scoreMin = integer(first(req.query.score_min), 0, 100);
  const scoreMax = integer(first(req.query.score_max), 0, 100);
  const genre = first(req.query.genre);
  const country = first(req.query.country);
  const sort = first(req.query.sort) || "tmdbpopular";
  const sortOrder = first(req.query.sort_order) || "desc";
  const cursor = first(req.query.cursor);

  if (!ALLOWED_TYPES.has(type) || !/^[a-z]{2}(,[a-z]{2}){0,9}$/.test(language) ||
      limitValue === null || yearMin === null || yearMax === null ||
      runtimeMin === null || runtimeMax === null || scoreMin === null || scoreMax === null ||
      (yearMin !== undefined && yearMax !== undefined && yearMin > yearMax) ||
      (runtimeMin !== undefined && runtimeMax !== undefined && runtimeMin > runtimeMax) ||
      (scoreMin !== undefined && scoreMax !== undefined && scoreMin > scoreMax) ||
      !date(first(req.query.released_from)) || !date(first(req.query.released_to)) ||
      (genre !== undefined && (genre.length > 200 || !/^[a-z0-9,-]+$/i.test(genre))) ||
      (country !== undefined && !/^[a-z]{2}(,[a-z]{2}){0,9}$/i.test(country)) ||
      !ALLOWED_SORTS.has(sort) || !["asc", "desc"].includes(sortOrder) ||
      (cursor !== undefined && (cursor.length > 2_000 || /[\r\n]/.test(cursor)))) {
    return fail(res, 400, "invalid_mdblist_catalogue_filters");
  }

  const upstreamURL = new URL(`${BASE}/${type}`);
  upstreamURL.searchParams.set("apikey", apiKey);
  upstreamURL.searchParams.set("language", language);
  upstreamURL.searchParams.set("limit", String(limit));
  upstreamURL.searchParams.set("sort", sort);
  upstreamURL.searchParams.set("sort_order", sortOrder);
  for (const [name, value] of [
    ["genre", genre],
    ["country", country],
    ["year_min", yearMin],
    ["year_max", yearMax],
    ["runtime_min", runtimeMin],
    ["runtime_max", runtimeMax],
    ["score_min", scoreMin],
    ["score_max", scoreMax],
    ["released_from", first(req.query.released_from)],
    ["released_to", first(req.query.released_to)],
    ["cursor", cursor],
  ] as const) {
    if (value !== undefined) upstreamURL.searchParams.set(name, String(value));
  }

  try {
    const upstream = await fetch(upstreamURL, {
      method: "GET",
      headers: { Accept: "application/json" },
      redirect: "error",
      signal: AbortSignal.timeout(8_000),
    });
    const body = await upstream.text();
    if (Buffer.byteLength(body, "utf8") > 4 * 1024 * 1024) {
      return fail(res, 502, "mdblist_response_too_large");
    }

    if (upstream.status === 202) {
      res.setHeader("Retry-After", upstream.headers.get("Retry-After") || "5");
      res.setHeader("Cache-Control", "no-store");
      return res.status(202).send(body);
    }
    if (upstream.status === 429) {
      res.setHeader("Retry-After", upstream.headers.get("Retry-After") || "60");
      return fail(res, 503, "mdblist_rate_limited");
    }
    if (!upstream.ok) {
      return fail(res, upstream.status === 403 ? 403 : 502, upstream.status === 403
        ? "mdblist_catalog_quota_or_access_denied"
        : "mdblist_upstream_error");
    }

    let payload: unknown;
    try {
      payload = JSON.parse(body);
    } catch {
      return fail(res, 502, "mdblist_invalid_json");
    }
    const root = payload as Record<string, unknown> | null;
    const collectionKey = type === "show" ? "shows" : "movies";
    if (!root || !Array.isArray(root[collectionKey]) || !root.pagination || typeof root.pagination !== "object") {
      return fail(res, 502, "mdblist_invalid_catalogue_shape");
    }

    res.setHeader("Cache-Control", "public, s-maxage=21600, stale-while-revalidate=86400");
    res.setHeader("Vercel-CDN-Cache-Control", "public, max-age=21600, stale-while-revalidate=86400");
    res.setHeader("Vercel-Cache-Tag", `eclipse-mdblist-${type}-${language.replaceAll(",", "-")}`);
    res.setHeader("Content-Type", "application/json; charset=utf-8");
    res.setHeader("X-Eclipse-Catalog-Cache", "cdn-6h");
    return res.status(200).send(body);
  } catch (error) {
    const timedOut = error instanceof Error && error.name === "TimeoutError";
    return fail(res, timedOut ? 504 : 502, timedOut ? "mdblist_timeout" : "mdblist_unavailable");
  }
}
