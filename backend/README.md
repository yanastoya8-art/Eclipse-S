# Eclipse auxiliary backend

This Vercel Functions project provides only the features that still require a
small server component:

- AI research requests, using server-side Gemini/OpenAI credentials.
- Short-lived internet share links for completed downloads and direct/HLS
  streams, backed by Vercel Blob.
- A health endpoint.

The catalogue database, importer, maintenance jobs, and server-side catalogue
proxy routes have been removed. The iOS app now obtains TMDB metadata directly
using the user's configured TMDB credential, resolves anime through AniList,
checks English-or-Spanish anime eligibility against MyDubList, and uses
Aniweeb only for per-episode detail-page labels.

## Deploy

1. Set the Vercel project's Root Directory to `backend`.
2. Configure these environment variables:
   - `GEMINI_API_KEY` — Google AI Studio API key.
   - `OPENAI_API_KEY` — OpenAI Responses API key.
   - `BLOB_READ_WRITE_TOKEN` — Vercel Blob read/write token.
   - Optional `GEMINI_MODEL` (default `gemini-2.5-flash`).
   - Optional `OPENAI_MODEL` (default `gpt-5.4`).
3. Create a Vercel Blob store in the same project and add its read/write token.
4. Deploy. The upload-token endpoint is
   `https://YOUR-DEPLOYMENT.vercel.app/api/share/upload-token`.
5. In Eclipse, open **Settings → Storage → Internet Share Links** and enter
   the backend HTTPS base URL without a trailing slash.

No catalogue API key, database connection, importer credential, admin token,
Cloudflare account, R2 bucket, or maintenance secret is required.

## AI research proxy

The iOS client sends a POST request to `/api/ai-research/{provider}`, where
provider is `gemini` or `openAI`, with JSON body
`{"payload":{...}}`. The server reconstructs the upstream request from the
prompt and selects the server-side key/model.

The function enforces POST-only requests, a 20 KB prompt limit, a 64 KB body
limit, a 25-second upstream timeout, and best-effort per-instance IP throttling.
Configure a Vercel Firewall rate-limit rule for `/api/ai-research/*` and
monitor provider usage.

## Internet download sharing

Completed downloads use a short-lived Vercel Blob client upload token from
`POST /api/share/upload-token`; the iOS app uploads the local file directly to
Vercel Blob. Direct and HLS stream links use `POST /api/share/create` and an
AES-GCM encrypted capability. The capability is encrypted with a key derived
from the server-side `BLOB_READ_WRITE_TOKEN`; provider headers and upstream
URLs are never exposed in the share URL.

- Links are public HTTPS URLs and can be opened on devices without Eclipse.
- Uploaded objects and stream capabilities expire after one day.
- Completed-file uploads are limited to 95 MiB per file.
- The stream endpoint forwards byte-range requests and rewrites HLS playlists,
  segments, initialization maps, and URI-based keys.
- The stream endpoint accepts only HTTPS hosts resolving to public IP
  addresses, revalidates redirects, and strips sensitive headers on
  cross-origin redirects and HLS references.
- Share-creation and upload-token endpoints have best-effort per-instance IP
  throttling. Serverless instances do not share the in-memory counter.
- Public Blob storage, function execution, and transfer may incur Vercel usage
  charges; monitor usage and billing limits.

HLS is proxied one playlist/segment request at a time; it is not downloaded or
repackaged into a standalone MP4.

Do not put provider keys or the Blob read/write token in GitHub Actions,
`Build.xcconfig`, `Info.plist`, or the IPA.
