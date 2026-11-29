import type { VercelRequest, VercelResponse } from "@vercel/node";

const MAX_DATASET_BYTES = 2 * 1024 * 1024;
const MAX_MAPPING_BYTES = 8 * 1024 * 1024;
const MAX_IDS = 250_000;
const UPSTREAM_TIMEOUT_MS = 8_000;
const BASE = "https://raw.githubusercontent.com/Joelis57/MyDubList/main/dubs";

type Language = "english" | "spanish";

type LanguageIndex = {
  available: boolean;
  malIds: number[];
  aniListIds: number[];
};

type Dataset = { dubbed: number[] };
type Mapping = { mal_id?: number; anilist_id?: number };

function json(res: VercelResponse, status: number, body: Record<string, unknown>) {
  res.setHeader("X-Content-Type-Options", "nosniff");
  res.setHeader("Content-Type", "application/json; charset=utf-8");
  if (status !== 200) res.setHeader("Cache-Control", "no-store, private");
  return res.status(status).json(body);
}

async function fetchBounded(url: string, maximumBytes: number): Promise<Uint8Array> {
  const response = await fetch(url, {
    method: "GET",
    headers: { Accept: "application/json,text/plain;q=0.9,*/*;q=0.8" },
    redirect: "error",
    signal: AbortSignal.timeout(UPSTREAM_TIMEOUT_MS),
  });
  if (!response.ok) throw new Error("upstream_unavailable");
  const declaredLength = Number(response.headers.get("content-length") || "0");
  if (declaredLength > maximumBytes) throw new Error("upstream_too_large");
  const bytes = new Uint8Array(await response.arrayBuffer());
  if (bytes.byteLength > maximumBytes) throw new Error("upstream_too_large");
  return bytes;
}

function validIDs(values: unknown): number[] {
  if (!Array.isArray(values) || values.length > MAX_IDS) return [];
  const ids = new Set<number>();
  for (const value of values) {
    if (typeof value === "number" && Number.isSafeInteger(value) &&
        value > 0 && value <= 100_000_000) ids.add(value);
  }
  return [...ids];
}

async function fetchLanguage(language: Language): Promise<Set<number>> {
  const bytes = await fetchBounded(
    `${BASE}/confidence/low/dubbed_${language}.json`,
    MAX_DATASET_BYTES,
  );
  const parsed: unknown = JSON.parse(new TextDecoder().decode(bytes));
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error("invalid_dataset");
  }
  return new Set(validIDs((parsed as Dataset).dubbed));
}

async function fetchMappings(): Promise<Map<number, number>> {
  const bytes = await fetchBounded(
    `${BASE}/mappings/mappings_anilist.jsonl`,
    MAX_MAPPING_BYTES,
  );
  const text = new TextDecoder().decode(bytes);
  const mappings = new Map<number, number>();
  for (const line of text.split(/\r?\n/)) {
    if (!line || line.length > 2_000) continue;
    try {
      const row = JSON.parse(line) as Mapping;
      const malID = row.mal_id;
      const aniListID = row.anilist_id;
      if (typeof malID === "number" && Number.isSafeInteger(malID) && malID > 0 &&
          typeof aniListID === "number" && Number.isSafeInteger(aniListID) &&
          aniListID > 0 && aniListID <= 100_000_000) {
        mappings.set(malID, aniListID);
      }
    } catch {
      // Ignore a malformed row; the MAL identifier remains usable.
    }
  }
  return mappings;
}

export default async function handler(req: VercelRequest, res: VercelResponse) {
  res.setHeader("X-Content-Type-Options", "nosniff");
  res.setHeader("Vary", "Accept-Encoding");
  if (req.method !== "GET") {
    res.setHeader("Allow", "GET");
    return json(res, 405, { error: "method_not_allowed" });
  }

  // English and Spanish are two independent MyDubList filters. Fetch both
  // concurrently and keep each result separate; a title needs either language,
  // never both. A failure in one language must not discard the other.
  const [englishResult, spanishResult, mappingsResult] = await Promise.allSettled([
    fetchLanguage("english"),
    fetchLanguage("spanish"),
    fetchMappings(),
  ]);

  const english = englishResult.status === "fulfilled" ? englishResult.value : null;
  const spanish = spanishResult.status === "fulfilled" ? spanishResult.value : null;
  // Do not publish a one-language index as complete: the client applies an
  // English OR Spanish filter and must never accidentally hide the missing
  // language's titles because one upstream dataset failed.
  if (!english || !spanish) {
    return json(res, 503, { error: "mydublist_language_index_incomplete" });
  }

  const mappings = mappingsResult.status === "fulfilled" ? mappingsResult.value : new Map<number, number>();
  const toIndex = (ids: Set<number> | null): LanguageIndex => {
    if (!ids) return { available: false, malIds: [], aniListIds: [] };
    const aniListIds: number[] = [];
    for (const malID of ids) {
      const aniListID = mappings.get(malID);
      if (aniListID) aniListIds.push(aniListID);
    }
    return {
      available: true,
      malIds: [...ids],
      aniListIds,
    };
  };

  const complete = english !== null && spanish !== null && mappingsResult.status === "fulfilled";
  const cacheControl = complete
    ? "public, s-maxage=21600, stale-while-revalidate=86400"
    : "public, s-maxage=60, stale-while-revalidate=300";
  res.setHeader("Cache-Control", cacheControl);
  res.setHeader("Vercel-CDN-Cache-Control", cacheControl);
  res.setHeader("Vercel-Cache-Tag", "eclipse-mydublist-english eclipse-mydublist-spanish");
  res.setHeader("X-Eclipse-MyDubList-Cache", complete ? "cdn-6h" : "partial-60s");

  return res.status(200).json({
    source: "MyDubList",
    license: "CC BY 4.0",
    fetchedAt: new Date().toISOString(),
    mappingAvailable: mappingsResult.status === "fulfilled",
    languages: {
      english: toIndex(english),
      spanish: toIndex(spanish),
    },
  });
}
