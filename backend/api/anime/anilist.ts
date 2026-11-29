import type { VercelRequest, VercelResponse } from "@vercel/node";

const MAX_QUERY_BYTES = 7_000;
const MAX_VARIABLES_BYTES = 3_000;
const MAX_RESPONSE_BYTES = 8 * 1024 * 1024;
const UPSTREAM_TIMEOUT_MS = 9_000;

function first(value: string | string[] | undefined): string | undefined {
  return Array.isArray(value) ? value[0] : value;
}

function json(res: VercelResponse, status: number, body: Record<string, unknown>) {
  res.setHeader("Cache-Control", "no-store, private");
  res.setHeader("Content-Type", "application/json; charset=utf-8");
  res.setHeader("X-Content-Type-Options", "nosniff");
  return res.status(status).json(body);
}

function parseVariables(raw: string | undefined): Record<string, unknown> | null {
  if (!raw) return {};
  if (Buffer.byteLength(raw, "utf8") > MAX_VARIABLES_BYTES) return null;
  try {
    const value: unknown = JSON.parse(raw);
    if (!value || typeof value !== "object" || Array.isArray(value)) return null;
    return value as Record<string, unknown>;
  } catch {
    return null;
  }
}

function isPublicReadOnlyQuery(query: string): boolean {
  const trimmed = query.trim();
  if (!trimmed || !(trimmed.startsWith("query") || trimmed.startsWith("{"))) return false;
  if (/\b(mutation|subscription)\b/i.test(trimmed)) return false;
  // Do not cache account-specific data even if a future client accidentally
  // sends a public-looking operation containing private viewer fields.
  if (/\b(viewer|user|accessToken|oauthToken)\b/i.test(trimmed)) return false;
  return true;
}

export default async function handler(req: VercelRequest, res: VercelResponse) {
  res.setHeader("X-Content-Type-Options", "nosniff");
  res.setHeader("Vary", "Accept-Encoding");

  if (req.method !== "GET") {
    res.setHeader("Allow", "GET");
    return json(res, 405, { error: "method_not_allowed" });
  }

  const query = first(req.query.query);
  const variablesRaw = first(req.query.variables);
  if (!query || Buffer.byteLength(query, "utf8") > MAX_QUERY_BYTES ||
      !isPublicReadOnlyQuery(query)) {
    return json(res, 400, { error: "invalid_public_query" });
  }

  const variables = parseVariables(variablesRaw);
  if (variables === null) return json(res, 400, { error: "invalid_variables" });

  try {
    const upstream = await fetch("https://graphql.anilist.co", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        "Accept": "application/json",
      },
      body: JSON.stringify({ query, variables }),
      signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
    });

    const responseText = await upstream.text();
    if (Buffer.byteLength(responseText, "utf8") > MAX_RESPONSE_BYTES) {
      return json(res, 502, { error: "upstream_response_too_large" });
    }

    if (!upstream.ok) {
      res.setHeader("Retry-After", upstream.headers.get("Retry-After") || "10");
      return json(res, upstream.status, { error: "anilist_unavailable" });
    }

    let payload: unknown;
    try {
      payload = JSON.parse(responseText);
    } catch {
      return json(res, 502, { error: "invalid_upstream_response" });
    }

    // GET requests are CDN-cacheable. A short fresh window plus stale-while-
    // revalidate means page changes do not force every device to wait for
    // AniList, while the stale window protects the five-second browse target.
    res.setHeader("Cache-Control", "public, s-maxage=300, stale-while-revalidate=900");
    res.setHeader("Vercel-CDN-Cache-Control", "public, max-age=300, stale-while-revalidate=900");
    res.setHeader("Vercel-Cache-Tag", "eclipse-anilist");
    res.setHeader("Content-Type", "application/json; charset=utf-8");
    res.setHeader("X-Eclipse-Catalog-Cache", "cdn-5m");
    return res.status(200).send(payload);
  } catch (error) {
    const timedOut = error instanceof Error && error.name === "TimeoutError";
    return json(res, timedOut ? 504 : 502, {
      error: timedOut ? "anilist_timeout" : "anilist_unavailable",
    });
  }
}
