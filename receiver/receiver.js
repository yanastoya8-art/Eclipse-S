/* Eclipse Google Cast Custom Web Receiver.
 * Only request headers for the media's own origin are forwarded. This prevents
 * provider credentials from being leaked to third-party segment or ad hosts.
 */
(function () {
  "use strict";

  const context = cast.framework.CastReceiverContext.getInstance();
  const playerManager = context.getPlayerManager();

  const forbiddenHeaders = new Set([
    "host", "content-length", "connection", "origin", "referer",
    "accept-encoding", "cookie"
  ]);

  function mediaHeaders(loadRequestData) {
    const headers = loadRequestData &&
      loadRequestData.media &&
      loadRequestData.media.customData &&
      loadRequestData.media.customData.eclipse &&
      loadRequestData.media.customData.eclipse.headers;
    if (!headers || typeof headers !== "object" || Array.isArray(headers)) return {};
    const safe = {};
    Object.keys(headers).forEach(function (name) {
      const value = headers[name];
      const normalized = name.toLowerCase();
      if (!forbiddenHeaders.has(normalized) &&
          /^[!#$%&'*+.^_`|~0-9A-Za-z-]+$/.test(name) &&
          typeof value === "string" && value.length <= 8192) {
        safe[name] = value;
      }
    });
    return safe;
  }

  playerManager.setMessageInterceptor(
    cast.framework.messages.MessageType.LOAD,
    function (request) {
      if (!request || !request.media) {
        return new cast.framework.messages.ErrorData(
          cast.framework.messages.ErrorType.LOAD_FAILED
        );
      }
      const media = request.media;
      const url = media.contentUrl || media.contentId;
      if (typeof url !== "string" || !/^https?:\/\//i.test(url)) {
        return new cast.framework.messages.ErrorData(
          cast.framework.messages.ErrorType.LOAD_FAILED
        );
      }
      media.contentUrl = url;
      return request;
    }
  );

  playerManager.setMediaPlaybackInfoHandler(function (loadRequestData, playbackConfig) {
    const media = loadRequestData && loadRequestData.media;
    const source = media && (media.contentUrl || media.contentId);
    let sourceOrigin = null;
    try {
      sourceOrigin = new URL(source).origin;
    } catch (_) {
      return null;
    }

    const headers = mediaHeaders(loadRequestData);
    function applyHeaders(requestInfo) {
      if (!requestInfo || typeof requestInfo.url !== "string") return requestInfo;
      try {
        if (new URL(requestInfo.url, source).origin !== sourceOrigin) return requestInfo;
      } catch (_) {
        return requestInfo;
      }
      requestInfo.headers = requestInfo.headers || {};
      Object.keys(headers).forEach(function (name) {
        requestInfo.headers[name] = headers[name];
      });
      return requestInfo;
    }

    playbackConfig.manifestRequestHandler = applyHeaders;
    playbackConfig.segmentRequestHandler = applyHeaders;
    playbackConfig.licenseRequestHandler = applyHeaders;
    return playbackConfig;
  });

  context.start();
})();
