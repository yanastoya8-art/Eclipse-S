# Eclipse Google Cast Web Receiver

This is the CAF (Cast Application Framework) custom Web Receiver used by Eclipse.
It keeps playback on the television, independently of the iPhone/iPad's local
MoltenVK or AVPlayer renderer, and applies provider request headers only to
requests made to the original media host.

## Deploy

A public HTTPS deployment is currently available at
https://eclipse-cast-receiver.vercel.app/ . The static deployment was created
from the receiver files in this repository. It is not yet linked to Git-based
automatic deployments, so future receiver changes must be redeployed.

Deploy this directory as a static HTTPS site. The deployed root must serve
`index.html` and `receiver.js` at stable HTTPS URLs. Do not put credentials
or provider tokens in this site; request headers arrive in the Cast LOAD
message from the paired sender.

## Register with Google Cast

A custom receiver cannot be launched with the Default Media Receiver ID.
Register a Custom Receiver in the Google Cast SDK Developer Console:

1. Register the HTTPS URL of this deployed `index.html` as the receiver URL.
2. Register each Cast device used for development.
3. Save the receiver and copy its 8-character application ID.
4. Replace `CC1AD845` in `Build.xcconfig` on the
   `ECLIPSE_CAST_RECEIVER_APPLICATION_ID` setting with the registered ID.
   The Info.plist receiver ID and Bonjour service are expanded from this one
   setting at build time.
5. Build and install Eclipse again.

Until an application ID is registered and configured, Eclipse safely falls back
to Google's Default Media Receiver. That fallback cannot use custom provider
headers; authenticated sources therefore continue to use the existing LG webOS
route where available.

## Supported media

The Cast receiver delegates decoding to the television's Cast receiver runtime.
Use HLS, DASH, MP4 or WebM streams with codecs supported by the target TV.
This does not make MKV, arbitrary codecs, DRM or every provider compatible.
Those cases require a compatible transcode/packaging service and are not
silently claimed as supported.

Provider headers are restricted to the original stream origin. This avoids
sending authorization headers to unrelated hosts referenced by a playlist.
Some providers whose segments or license endpoints live on separate hosts
will need an explicit trusted-host policy or a server-side streaming gateway.
