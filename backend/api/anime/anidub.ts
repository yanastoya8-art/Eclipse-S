import type { VercelRequest, VercelResponse } from "@vercel/node";

const BASE = "https://api.anidub.moe/v1/anime/browse";
const MAX_RESPONSE_BYTES = 3 * 1024 * 1024;
const UPSTREAM_TIMEOUT_MS = 8_000;
const ALLOWED_LANGUAGES = new Set(["en", "es", "es-419", "es-es"]);
const ALLOWED_FORMATS = new Set(["TV", "TV_SHORT", "MOVIE", "OVA", "ONA", "SPECIAL"]);
const ALLOWED_SORTS = new Set(["popularity", "score", "newest", "recent_dub", "title"]);
const ALLOWED_DUB_STATUSES = new Set(["dubbed", "in_production", "announced", "none", "unknown"]);
const ALLOWED_STATUSES = new Set(["RELEASING", "FINISHED", "NOT_YET_RELEASED", "HIATUS", "CANCELLED"]);
const ALLOWED_GENRES = new Set([
  "Action", "Adventure", "Comedy", "Drama", "Ecchi", "Fantasy", "Hentai",
  "Horror", "Mahou Shoujo", "Mecha", "Music", "Mystery", "Psychological",
  "Romance", "Sci-Fi", "Slice of Life", "Sports", "Supernatural", "Thriller",
]);

function first(value: string | string[] | undefined): string | undefined {
  return Array.isArray(value) ? value[0] : value;
}

function fail(res: VercelResponse, status: number, error: string) {
  res.setHeader("Cache-Control", "no-store, private");
  res.setHeader("X-Content-Type-Options", "nosniff");
  return res.status(status).json({ error });
}

function boundedInteger(value: string | undefined, fallback: number, min: number, max: number): number | null {
  if (value === undefined) return fallback;
  if (!/^\d+$/.test(value)) return null;
  const parsed = Number(value);
  return Number.isSafeInteger(parsed) && parsed >= min && parsed <= max ? parsed : null;
}

function validList(value: string | string[] | undefined, allowed: Set<string>, maximum: number): string[] | null {
  const values = value === undefined ? [] : Array.isArray(value) ? value : [value];
  if (values.length > maximum || values.some((item) => !allowed.has(item))) return null;
  return [...new Set(values)];
}

export default async function handler(req: VercelRequest, res: VercelResponse) {
  res.setHeader("X-Content-Type-Options", "nosniff");
  if (req.method !== "GET") {
    res.setHeader("Allow", "GET");
    return fail(res, 405, "method_not_allowed");
  }

  const language = first(req.query.language) || "en";
  const page = boundedInteger(first(req.query.page), 1, 1, 10_000);
  const limit = boundedInteger(first(req.query.limit), 24, 1, 100);
  const yearFrom = boundedInteger(first(req.query.yearFrom), 0, 0, 2100);
  const yearTo = boundedInteger(first(req.query.yearTo), 0, 0, 2100);
  const adult = first(req.query.adult) || "hide";
  const dubbed = first(req.query.dubbed) || "any";
  const sort = first(req.query.sort) || "popularity";
  const query = first(req.query.q);
  const formats = validList(req.query.format, ALLOWED_FORMATS, 6);
  const genres = validList(req.query.genre, ALLOWED_GENRES, 12);
  const dubStatuses = validList(req.query.dubStatus, ALLOWED_DUB_STATUSES, 5);
  const statuses = validList(req.query.status, ALLOWED_STATUSES, 5);

  if (!ALLOWED_LANGUAGES.has(language) || page === null || limit === null ||
      yearFrom === null || yearTo === null || (yearFrom > 0 && yearTo > 0 && yearFrom > yearTo) ||
      !formats || !genres || !dubStatuses || !statuses ||
      !ALLOWED_SORTS.has(sort) || !["show", "hide", "only"].includes(adult) ||
      !["any", "full", "partial"].includes(dubbed) ||
      (query !== undefined && (query.length > 120 || query.trim().length < 2))) {
    return fail(res, 400, "invalid_anidub_catalogue_filters");
  }

  const upstreamURL = new URL(BASE);
  upstreamURL.searchParams.set("language", language);
  upstreamURL.searchParams.set("page", String(page));
  upstreamURL.searchParams.set("limit", String(limit));
  upstreamURL.searchParams.set("adult", adult);
  upstreamURL.searchParams.set("dubbed", dubbed);
  upstreamURL.searchParams.set("sort", sort);
  for (const status of (dubStatuses.length ? dubStatuses : ["dubbed"])) {
    upstreamURL.searchParams.append("dubStatus", status);
  }
  if (query?.trim()) upstreamURL.searchParams.set("q", query.trim());
  if (yearFrom > 0) upstreamURL.searchParams.set("yearFrom", String(yearFrom));
  if (yearTo > 0) upstreamURL.searchParams.set("yearTo", String(yearTo));
  for (const format of formats) upstreamURL.searchParams.append("format", format);
  for (const genre of genres) upstreamURL.searchParams.append("genre", genre);
  for (const status of statuses) upstreamURL.searchParams.append("status", status);

  try {
    const headers: Record<string, string> = { Accept: "application/json" };
    const apiKey = process.env.ANIDUB_API_KEY?.trim();
    if (apiKey) headers["X-Api-Key"] = apiKey;

    const upstream = await fetch(upstreamURL, {
      method: "GET",
      headers,
      redirect: "error",
      signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    });
    const body = await upstream.text();
    if (Buffer.byteLength(body, "utf8") > MAX_RESPONSE_BYTES) {
      return fail(res, 502, "anidub_response_too_large");
    }
    if (!upstream.ok) {
      if (upstream.status === 429) {
        res.setHeader("Retry-After", upstream.headers.get("Retry-After") || "60");
        return fail(res, 503, "anidub_rate_limited");
      }
      return fail(res, 502, "anidub_upstream_error");
    }

    let payload: unknown;
    try {
      payload = JSON.parse(body);
    } catch {
      return fail(res, 502, "anidub_invalid_json");
    }
    if (!payload || typeof payload !== "object" || Array.isArray(payload) ||
        !Array.isArray((payload as { results?: unknown }).results)) {
      return fail(res, 502, "anidub_invalid_catalogue_shape");
    }

    res.setHeader("Cache-Control", "public, s-maxage=3600, stale-while-revalidate=21600");
    res.setHeader("Vercel-CDN-Cache-Control", "public, max-age=3600, stale-while-revalidate=21600");
    res.setHeader("Vercel-Cache-Tag", `eclipse-anidub-${language}`);
    res.setHeader("Content-Type", "application/json; charset=utf-8");
    res.setHeader("X-Eclipse-Catalog-Cache", "cdn-1h");
    return res.status(200).send(JSON.stringify({
      ...(payload as Record<string, unknown>),
      source: "AniDub",
      language,
    }));
  } catch (error) {
    const timedOut = error instanceof Error && error.name === "TimeoutError";
    return fail(res, timedOut ? 504 : 502, timedOut ? "anidub_timeout" : "anidub_unavailable");
  }
}
