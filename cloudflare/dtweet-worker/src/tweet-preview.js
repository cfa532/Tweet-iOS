// Preview crawlers need HTML before TweetWeb's JavaScript runs. Keep this
// separate from browser navigation, which must still redirect to the HTTP app.
import { connect } from "cloudflare:sockets";

const PREVIEW_CRAWLER = /Linespider|facebookexternalhit|Facebot|Twitterbot|LinkedInBot|Slackbot|Discordbot|WhatsApp|TelegramBot/i;
const MIMEI_ID = /^[A-Za-z0-9_-]{27}$/;
const GUEST_ID = "000000000000000000000000000";

export async function tweetPreview(request, url, env, origin) {
  const route = url.pathname.match(/^\/tweet\/([A-Za-z0-9_-]{27})\/([A-Za-z0-9_-]{27})(\/preview-image(?:\.(?:png|jpg|jpeg))?)?\/?$/);
  if (!route) return null;
  const isImage = Boolean(route[3]);
  // `?card=1` is used by the iOS share sheet for an explicit preview request.
  // It bypasses the crawler whitelist so WeChat can read OG tags even when its
  // user agent is not listed; human browsers are redirected by the page script.
  const isCardRequest = !isImage && url.searchParams.get("card") === "1";
  // Image loaders need not use the page crawler's user agent. This endpoint
  // resolves only the public tweet's selected attachment, never an input URL.
  if (isImage ? !["GET", "HEAD"].includes(request.method)
    : request.method !== "GET" || (!isCardRequest && !PREVIEW_CRAWLER.test(request.headers.get("user-agent") || ""))) {
    return null;
  }

  // One deadline covers discovery and all node reads, including losing races.
  const signal = AbortSignal.timeout(8000);
  // Debug builds read a different backend app; the caller may pass its app ID.
  // Fall back to the release app for old links.
  const requestedAppId = url.searchParams.get("appId");
  const appId = MIMEI_ID.test(requestedAppId || "") ? requestedAppId : env.PREVIEW_APP_ID;
  const [, tweetId, authorId] = route;
  // `card=1` is a preview-only switch; never let it leak into the app URL or
  // the image endpoint.
  const cleanSearch = new URLSearchParams(url.search);
  cleanSearch.delete("card");
  cleanSearch.delete("v");
  cleanSearch.delete("appId");
  const cleanQuery = cleanSearch.toString();
  const querySuffix = cleanQuery ? `?${cleanQuery}` : "";
  // Keep appId for the backend and v as an image-cache buster. WeChat may
  // otherwise reuse an earlier failed image fetch for the same URL.
  const imageSearch = new URLSearchParams(url.search);
  imageSearch.delete("card");
  const imageQuery = imageSearch.toString();
  const imageQuerySuffix = imageQuery ? `?${imageQuery}` : "";
  const browserURL = `${origin}/#tweet/${tweetId}/${authorId}${querySuffix}`;
  const canonicalURL = `https://dtweet.com/tweet/${tweetId}/${authorId}${querySuffix}`;
  const headers = {
    "content-type": "text/html; charset=utf-8",
    "cache-control": "no-store",
    "vary": "User-Agent, Accept",
    "x-content-type-options": "nosniff",
  };

  try {
    if (!MIMEI_ID.test(appId || "")) throw new Error("PREVIEW_APP_ID is not configured");
    const parentAuthorId = url.searchParams.get("parentAuthorId");
    const storageOwnerId = url.searchParams.get("fromComment") === "true" && MIMEI_ID.test(parentAuthorId || "")
      ? parentAuthorId : authorId;
    const source = await readTweet(tweetId, authorId, storageOwnerId, origin, appId, signal);
    if (source.tweet.isPrivate) {
      return new Response("Private tweet", { status: 403, headers });
    }

    let mediaSource = source;
    // Match native sharing: a quote with no attachments uses the original's
    // image. Read only one quoted level and never expose private quoted data.
    if (!source.tweet.attachments?.length && MIMEI_ID.test(source.tweet.originalTweetId || "") && MIMEI_ID.test(source.tweet.originalAuthorId || "")) {
      const original = await readTweet(
        source.tweet.originalTweetId, source.tweet.originalAuthorId,
        source.tweet.originalAuthorId, origin, appId, signal,
      );
      if (!original.tweet.isPrivate) mediaSource = original;
    }

    // A body-only post gets a fixed 23-character title, and the summary starts
    // at the next character. No ellipsis and no dropped text: the two card
    // lines read as one continuous body. A stored title is only a fallback.
    const content = (source.tweet.content || "").replace(/\s+/g, " ").trim();
    const cardText = splitCardText(content, 23);
    const title = cardText.title || excerpt(source.tweet.title || "", 100) || "Tweet";
    const description = excerpt(cardText.rest, 240) || "View this tweet on Tweet.";
    // The first file owns the card. Never scan later files for an image when
    // the first is a video without a poster, audio, or a document.
    const attachment = mediaSource.tweet.attachments?.[0];
    const attachmentType = attachment?.type?.toLowerCase();
    const mid = attachmentType === "image" ? attachment.previewMid || attachment.mid
      : ["video", "hls_video"].includes(attachmentType) ? attachment.previewMid : null;
    let imageURL = "https://dtweet.com/ic_splash.png";
    if (mid) {
      if (!/^[A-Za-z0-9_-]+$/.test(mid || "")) throw new Error("Invalid image reference");
      if (isImage) {
        // WeChat rejects the full-size PNG on some cards. The .jpg endpoint
        // returns a 300x300 JPEG thumbnail, small enough for its card cache.
        if (/\.jpe?g$/i.test(url.pathname)) {
          const sourcePath = url.pathname.replace(/\.jpe?g$/i, ".png");
          const source = `${url.origin}${sourcePath}${url.search}`;
          const resized = await fetch(
            `https://wsrv.nl/?url=${encodeURIComponent(source)}&w=300&h=300&fit=cover&output=jpg&q=80`,
            { signal }
          );
          if (resized.ok) {
            const body = await resized.arrayBuffer();
            return new Response(request.method === "HEAD" ? null : body, {
              headers: {
                "content-type": "image/jpeg",
                "content-length": String(body.byteLength),
                "cache-control": "no-store",
                "x-content-type-options": "nosniff",
              },
            });
          }
        }
        const upstream = await providerData(new URL(`${mediaSource.route}/${mid.length > 27 ? "ipfs" : "mm"}/${mid}`), signal, 8 * 1024 * 1024);
        const type = upstream.contentType.split(";")[0].trim().toLowerCase();
        // This response lives on our public domain; serve raster image bytes
        // only, so a provider cannot turn an image URL into active HTML/SVG.
        if (!["image/jpeg", "image/png", "image/gif", "image/webp", "image/avif"].includes(type)) {
          throw new Error(`Provider returned unsupported image type: ${type}`);
        }
        return new Response(request.method === "HEAD" ? null : upstream.body, {
          headers: {
            "content-type": type,
            "content-length": String(upstream.body.byteLength),
            "cache-control": "no-store",
            "x-content-type-options": "nosniff",
          },
        });
      }
      imageURL = `https://dtweet.com/tweet/${tweetId}/${authorId}/preview-image.jpg${imageQuerySuffix}`;
    } else if (isImage) {
      return new Response("No preview image", { status: 404, headers });
    }

    // Keep this landing page for card requests. WeChat also navigates this same
    // URL when the card is tapped; an automatic redirect (JS or meta) makes its
    // preview renderer miss the OG tags and produce a title-only card.
    return new Response(`<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
<title>${escapeHTML(title)}</title>
<meta property="og:type" content="article">
<meta property="og:site_name" content="Tweet">
<meta property="og:url" content="${escapeHTML(canonicalURL)}">
<meta property="og:title" content="${escapeHTML(title)}">
<meta property="og:description" content="${escapeHTML(description)}">
<meta property="og:image" content="${escapeHTML(imageURL)}">
<meta property="og:image:secure_url" content="${escapeHTML(imageURL)}">
<meta name="twitter:image" content="${escapeHTML(imageURL)}">
<meta name="twitter:card" content="summary_large_image">
<style>
  :root { color-scheme: light dark; }
  * { box-sizing: border-box; }
  body {
    margin: 0;
    padding: max(28px, env(safe-area-inset-top)) 20px 48px;
    background: Canvas;
    color: CanvasText;
    font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Hiragino Sans GB", sans-serif;
    -webkit-text-size-adjust: 100%;
  }
  main { max-width: 680px; margin: 0 auto; }
  h1 { margin: 0 0 14px; font-size: clamp(21px, 5.6vw, 28px); line-height: 1.35; letter-spacing: -0.01em; }
  p { margin: 0 0 20px; font-size: clamp(16px, 4.4vw, 19px); line-height: 1.75; }
  .actions { display: flex; flex-wrap: wrap; gap: 10px; }
  .open, .share {
    display: inline-block;
    padding: 12px 20px;
    border: 0;
    border-radius: 10px;
    font-family: inherit;
    font-size: 17px;
    font-weight: 600;
    text-decoration: none;
    cursor: pointer;
  }
  .open { background: #111; color: #fff; }
  .share { background: #e5e7eb; color: #111; }
  .hint { margin-top: 32px; color: #6b7280; font-size: 13px; line-height: 1.6; }
  @media (prefers-color-scheme: dark) {
    .open { background: #fff; color: #111; }
    .share { background: #374151; color: #fff; }
    .hint { color: #9ca3af; }
  }
</style>
</head><body><main>
<h1>${escapeHTML(title)}</h1>
<p>${escapeHTML(description)}</p>
<div class="actions">
  <a class="open" href="${escapeHTML(canonicalURL)}" target="_blank" rel="noopener">打开推文</a>
  <button class="share" id="share" type="button">分享</button>
</div>
<p class="hint">如果页面显示异常，请点右上角 ···，选择“在浏览器中打开”。</p>
</main>
<script>
(function () {
  var button = document.getElementById('share');
  if (!button) return;
  button.addEventListener('click', async function () {
    var url = location.href;
    if (navigator.share) {
      try {
        await navigator.share({ url: url });
        return;
      } catch (error) {
        if (error && error.name === 'AbortError') return;
      }
    }
    try {
      await navigator.clipboard.writeText(url);
      button.textContent = '链接已复制';
    } catch (error) {
      button.textContent = '请点右上角 ··· 分享';
    }
  });
})();
</script>
</body></html>`, { headers });
  } catch (error) {
    console.error(isImage ? "Tweet preview image failed" : "Tweet preview failed", tweetId, String(error));
    // Report failure instead of caching an invented card for unavailable data.
    return new Response(`<a href="${escapeHTML(browserURL)}">Open tweet</a>`, { status: 503, headers });
  }
}

async function entry(route, appId, name, params, signal) {
  const url = new URL("/entry", route);
  url.search = new URLSearchParams({ aid: appId, ver: "last", version: "v2", entry: name, ...params });
  const response = await providerData(url, signal);
  const envelope = JSON.parse(new TextDecoder().decode(response.body));
  if (envelope?.success !== true || envelope.data == null) {
    throw new Error(`${name}: ${envelope?.message || "No data"}`);
  }
  return envelope.data;
}

async function providers(origin, mid, signal) {
  const url = new URL("/getvar", origin);
  url.search = new URLSearchParams({ name: "mmprovs", arg0: mid });
  const response = await fetch(url, { signal, redirect: "manual", headers: { accept: "application/json" } });
  if (!response.ok) throw new Error(`Provider discovery: HTTP ${response.status}`);
  const nodes = await response.json();
  if (!Array.isArray(nodes) || nodes.length === 0) throw new Error("No providers");
  // Use one public IPv4 endpoint per node. Private announcements are valid
  // Leither routes, but cannot serve a public chat preview.
  const routes = nodes.map((node) => node.Addrs.map((address) => {
    const match = address.match(/^\/ip4\/([0-9.]+)\/tcp\/(\d+)$/);
    return match ? publicIPv4Origin(`${match[1]}:${match[2]}`) : null;
  }).find(Boolean)).filter(Boolean);
  if (routes.length === 0) throw new Error("No public preview providers");
  return routes.slice(0, 3);
}

async function readTweet(tweetId, authorId, storageOwnerId, origin, appId, signal) {
  const read = async (route, readSignal) => {
    const tweet = await entry(route, appId, "get_tweet", { tweetid: tweetId, appuserid: GUEST_ID }, readSignal);
    if (tweet?.mid !== tweetId || tweet.authorId !== authorId) throw new Error("Tweet identity mismatch");
    return { tweet, route };
  };
  // Ordinary reads only: previewing a link must not force synchronization.
  // A new tweet can be absent on an author provider; discover the tweet itself
  // once in that case, preserving the shared clients' author-first policy.
  try {
    const authorRoutes = await providers(origin, storageOwnerId, signal);
    const authorRoute = await firstProviderRead(authorRoutes, async (route, readSignal) => {
      const user = await entry(route, appId, "get_user", { userid: storageOwnerId }, readSignal);
      if (user?.mid !== storageOwnerId) throw new Error("Provider cannot serve the author");
      return route;
    }, signal);
    return await read(authorRoute, signal);
  } catch {
    const tweetRoutes = await providers(origin, tweetId, signal);
    return firstProviderRead(tweetRoutes, read, signal);
  }
}

async function firstProviderRead(routes, read, signal) {
  const controller = new AbortController();
  const abort = () => controller.abort(signal.reason);
  signal.addEventListener("abort", abort, { once: true });
  try {
    signal.throwIfAborted();
    return await Promise.any(routes.map((route) => read(route, controller.signal)));
  } finally {
    // Close losing sockets before another read starts; Workers limit the
    // number of open connections per request.
    controller.abort();
    signal.removeEventListener("abort", abort);
  }
}

async function providerData(url, signal, maxBytes = 1024 * 1024) {
  // Worker fetch rejects bare IPs. Leither's nid forwarding requires a system
  // session, so use its normal anonymous HTTP entry on the announced node.
  // HTTP/1.0 + Connection: close gives an uncompressed, EOF-delimited response
  // without implementing a general HTTP client or following redirects.
  signal.throwIfAborted();
  const socket = connect({ hostname: url.hostname, port: Number(url.port || 80) });
  const abort = () => { void socket.close().catch(() => {}); };
  signal.addEventListener("abort", abort, { once: true });
  try {
    const writer = socket.writable.getWriter();
    try {
      await writer.write(new TextEncoder().encode(
        `GET ${url.pathname}${url.search} HTTP/1.0\r\nHost: ${url.host}\r\nAccept: */*\r\nAccept-Encoding: identity\r\nConnection: close\r\n\r\n`,
      ));
    } finally {
      writer.releaseLock();
    }
    const reader = socket.readable.getReader();
    const chunks = [];
    let bytes = 0;
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (done) break;
        bytes += value.byteLength;
        if (bytes > maxBytes) throw new Error(`Preview response exceeds ${maxBytes} bytes`);
        chunks.push(value);
      }
    } finally {
      reader.releaseLock();
    }
    signal.throwIfAborted();
    // Keep binary media intact. Only headers and JSON entry callers are
    // decoded as text; JPEG/PNG data must never pass through TextDecoder.
    const response = new Uint8Array(bytes);
    let offset = 0;
    for (const chunk of chunks) {
      response.set(chunk, offset);
      offset += chunk.byteLength;
    }
    let boundary = -1;
    for (let i = 0; i + 3 < bytes; i++) {
      if (response[i] === 13 && response[i + 1] === 10 && response[i + 2] === 13 && response[i + 3] === 10) {
        boundary = i;
        break;
      }
    }
    if (boundary === -1) throw new Error("Invalid provider HTTP response");
    const headers = new TextDecoder().decode(response.subarray(0, boundary));
    if (!/^HTTP\/1\.[01] 2\d\d(?: |\r\n)/.test(headers)) {
      throw new Error(`Provider ${headers.split("\r\n")[0]}`);
    }
    const contentType = headers.match(/^content-type:\s*([^\r\n]+)/im)?.[1] || "";
    return { body: response.subarray(boundary + 4), contentType };
  } finally {
    signal.removeEventListener("abort", abort);
    await socket.close().catch(() => {});
  }
}

function publicIPv4Origin(address) {
  // Node discovery intentionally returns private routes when none are public.
  // A chat service must be able to fetch its preview image from the internet.
  const match = typeof address === "string" && address.match(/^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3}):(\d+)$/);
  if (!match) return null;
  const [a, b, c, d, port] = match.slice(1).map(Number);
  if ([a, b, c, d].some((part) => part > 255) || port < 1 || port > 65535 ||
      a === 0 || a === 10 || a === 127 || a >= 224 ||
      (a === 100 && b >= 64 && b <= 127) || (a === 169 && b === 254) ||
      (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168) ||
      (a === 192 && b === 0 && (c === 0 || c === 2)) || (a === 192 && b === 88 && c === 99) ||
      (a === 198 && b >= 18 && b <= 19) || (a === 198 && b === 51 && c === 100) ||
      (a === 203 && b === 0 && c === 113)) return null;
  return `http://${a}.${b}.${c}.${d}:${port}`;
}

function splitCardText(value, titleLength = 23) {
  const text = String(value || "").replace(/\s+/g, " ").trim();
  const characters = Array.from(text);
  if (characters.length === 0) return { title: "", rest: "" };

  return {
    title: characters.slice(0, titleLength).join("").trim(),
    rest: characters.slice(titleLength).join("").trim(),
  };
}

function excerpt(value, limit) {
  const text = value.replace(/\s+/g, " ").trim();
  const characters = Array.from(text);
  return characters.length > limit ? characters.slice(0, limit).join("") + "…" : text;
}

function escapeHTML(value) {
  return value.replace(/[&<>"']/g, (character) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[character]));
}
