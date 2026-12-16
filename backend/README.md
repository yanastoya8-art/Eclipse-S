# Eclipse backend

This is the Vercel Functions project used by Eclipse. It provides the Spanish-language anime dub research proxy, public links for completed downloads, and expiring direct/HLS stream links.

## Deploy

1. Create or use the Vercel project linked to `yanastoya8-art/Eclipse-S`.
2. Set the project's **Root Directory** to `backend`.
3. Add these Environment Variables in Vercel (Preview and Production as appropriate):
   - `GEMINI_API_KEY` — Google AI Studio API key.
   - `OPENAI_API_KEY` — OpenAI Responses API key.
   - `TMDB_API_KEY` — server-side TMDB API key for catalogue imports and metadata requests. Do not place this key in the IPA or an app setting.
   - `BLOB_READ_WRITE_TOKEN` — Vercel Blob read/write token for public, expiring download uploads.
   - Optional `GEMINI_MODEL` (default `gemini-2.5-flash`).
   - Optional `OPENAI_MODEL` (default `gpt-5.4`).
4. Create a Vercel Blob store in the same Vercel project and add its read/write token as `BLOB_READ_WRITE_TOKEN`.
5. Deploy. The upload-token endpoint is `https://YOUR-DEPLOYMENT.vercel.app/api/share/upload-token`.
6. In Eclipse, open **Settings → Storage → Internet Share Links** and enter the backend's HTTPS base URL (without a trailing slash).

No Cloudflare account, Worker, R2 bucket, Cloudflare API token, admin token, or encryption key is used.


## Server-side catalogue and metadata cache

The iOS client can use three read-only backend routes:

- `GET /api/anime/anilist` forwards bounded public AniList GraphQL reads and caches successful responses for five minutes, with a fifteen-minute stale-while-revalidate window.
- `GET /api/anime/mydublist` fetches the English and Spanish MyDubList datasets independently and concurrently, maps MAL IDs to AniList IDs where possible, and caches the combined language indexes for six hours. Each language remains separately identifiable so the app can apply OR semantics (English **or** Spanish) without requiring both. The MyDubList dataset is CC BY 4.0; the app must display attribution to MyDubList and link to https://mydublist.com.
- `GET /api/anime/anidub?language=en|es-419|es-es&page=1&limit=24` proxies AniDub's documented dub catalogue with bounded filters, server-side caching and optional `ANIDUB_API_KEY` support. It exposes AniList/MAL identity, dub status, episode counts and verification timestamps; it does not expose playback URLs. AniDub allows 100 anonymous requests per day, so the endpoint caches each filter/page for one hour (stale for six hours).
- `GET /api/catalog/mdblist?type=show&language=en&limit=100&cursor=...` proxies MDBList's cursor-paginated show/movie catalogues. Eclipse uses `language=en` for the English original-language catalogue, not as evidence of an English dub. It keeps the API key server-side in `MDBLIST_API_KEY`, forwards MDBList's 202/retry and quota responses, and caches successful pages for six hours on the edge (MDBList's own catalogue cache is also six hours).
- `GET /api/catalog/anikoto?url=...` fetches only allowlisted Anikoto catalogue pages (`/filter`, `/latest-updated`) and descriptive `/watch/<slug>/ep-<n>` pages. It never follows player, iframe, episode-stream, or media URLs. The app keeps the existing Anikoto card parser and filtering logic.
- `GET /api/catalog/tmdb?path=...&params=...` forwards allowlisted public TMDB catalogue and metadata reads. The backend uses the server-side `TMDB_API_KEY` environment variable; the iOS app never receives or stores the key. A request-header key remains supported only as a compatibility fallback. Successful public responses are cached for five minutes, with a fifteen-minute stale-while-revalidate window.

The iOS client uses the existing **Settings → Storage → Internet Share Links** backend URL as its base URL and falls back to direct provider requests if a proxy is unavailable. The backend does not solve CAPTCHAs, imitate challenge tokens, or bypass provider access controls. A provider challenge is treated as an unavailable source.

These caches reduce repeated network round trips and help warm pages return quickly. They do not guarantee that a cold request from an external provider will finish within five seconds. The five-second page target still depends on network conditions, provider response times, and the number of results that survive the user's filters.

## Internet download sharing

Completed downloads use a short-lived Vercel Blob client upload token from `POST /api/share/upload-token`; the iOS app uploads the local file directly to Vercel Blob. Direct and HLS stream links use `POST /api/share/create` and an AES-GCM encrypted capability. The capability is encrypted with a key derived from the server-side `BLOB_READ_WRITE_TOKEN`; provider headers and upstream URLs are never exposed in the share URL. The Vercel read/write token remains server-side and is never embedded in the app.

- Links are public HTTPS URLs and can be opened on devices that do not have Eclipse installed.
- Uploaded objects and stream capabilities expire after one day.
- The current completed-file upload limit is 95 MiB per file.
- The stream endpoint forwards byte-range requests and rewrites HLS master/media playlists, including variant playlists, segments, initialization maps, and URI-based keys.
- The stream endpoint accepts only HTTPS hosts that resolve to public IP addresses, revalidates redirects, and strips authorization/cookie/API-key headers on cross-origin redirects and HLS references.
- The share-creation and upload-token endpoints have best-effort per-instance IP throttling. Serverless instances do not share the in-memory counter. The current Vercel Hobby plan rejects Firewall rate-limit rules, so this is not a global abuse-control boundary; use a plan with Firewall rate limiting or add a shared rate-limit store before opening uploads and stream-link creation to broad public use.
- Public Blob storage, function execution, and transfer may incur Vercel usage charges. Review usage and billing limits.
- HLS is proxied one playlist/segment request at a time; it is not downloaded or repackaged into a standalone MP4.

## AI research proxy

The iOS client sends a POST request to `/api/ai-research/{provider}`, where provider is `gemini` or `openAI`, with JSON body `{"payload":{...}}`. The server reconstructs the upstream request from the prompt and selects the server-side key/model. The upstream response shape is returned to the existing iOS grounding and source-validation code.

The function enforces POST-only requests, a 20 KB prompt limit, a 64 KB body limit, a 25-second upstream timeout, and best-effort per-instance IP throttling. Configure a Vercel Firewall rate-limit rule for `/api/ai-research/*` and monitor provider usage.

Do not put provider keys or the Blob read/write token in GitHub Actions, `Build.xcconfig`, `Info.plist`, or the IPA.

## Additional dub catalogue/provider research

| Provider | Media | What it contributes | Integration status |
| --- | --- | --- | --- |
| [AniDub](https://api.anidub.moe/) | Anime | English, Latin-American Spanish and Castilian Spanish dub-status catalogue with AniList/MAL IDs | Integrated into the anime Browse race through `/api/anime/anidub` |
| [Anikoto](https://anikoto.cz/filter) | Anime | English Dub filter catalogue | Existing provider; retained |
| [MDBList](https://api.mdblist.com/docs/) | TV shows and movies | Cursor-paginated original-language catalogue; Eclipse requests English-original TV only | Integrated into TV Browse as a parallel source; requires `MDBLIST_API_KEY` in Vercel |
| [Latam Stream](https://latam-stream.onrender.com/#/peliculas) | Movies and series | Explicit Latino, Castellano, Dual, Multi and subtitled labels; currently a small catalogue (about 229 movies and 96 series) | Primary Spanish catalogue candidate; no stable public paginated API was confirmed, so not scraped on every refresh |
| [PlayLatinSRC](https://playlatinsrc.co/) | Movies and series | Large title lookup catalogue with Latino, Castellano and subtitled version labels; IMDb-ID lookup | Candidate for per-title Spanish-audio verification; no public paginated catalogue API confirmed |
| [Streaming Availability API](https://docs.movieofthenight.com/resource/shows) | Movies and series | Broad catalogue with per-provider audio/subtitle language metadata | Strong future verification source; requires its own API key |
| [AnimES](https://pigamer37.alwaysdata.net/manifest.json) | Anime | Public Stremio manifest with AnimeAV1, Henaojara, TioAnime and Latanime catalogues; Latanime exposes `latino` and `castellano` genre tags | Manifest verified; catalogue adapter not yet wired into the built-in race |
| [DubFinder](https://dubfinder.app/) | Anime | Large English/Spanish dub-tracking catalogue | Candidate only; no documented stable public API confirmed |
| [Spanish Streams](https://stremio-addons.net/addons/spanish-streams) | Movies and series | Advertises Spanish-audio-only catalogues and streams | Manifest status is still listed as checking; not enabled automatically |
| [WebStreamrMBG](https://87d6a6ef6b58-webstreamrmbg.baby-beamup.club/manifest.json) | Movies and series | Stream-only addon with separate Castilian and Latin-American Spanish options and Cuevana among its sources | Manifest verified, but it declares no catalogues; playback provider, not a Browse catalogue |
| [NoTorrent](https://notorrent.github.io/stremio/) | Movies and series | Broad streaming-service TV catalogue and 25K+ movie catalogue in English and Spanish | Candidate; language-specific audio guarantees need verification |

**Language rule:** a title appearing in a provider catalogue is not, by itself, proof that every episode or stream has the selected audio. Provider catalogue evidence and per-stream/per-episode audio verification remain separate.
