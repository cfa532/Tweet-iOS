# WeChat Rich Share Cards

This document records how Tweet shares tweets to WeChat as rich link cards
(title, summary, and thumbnail), the approaches that failed, and the final
implementation. It covers the iOS share sheet, the `dtweet.com` Worker, and the
`t1.www33.shop` browser host.

## Goal

A tweet shared to WeChat should appear as a link card with:

- a title generated from the tweet body;
- a summary generated from the remaining body text;
- a thumbnail taken from the first attachment;
- a working link back to the tweet.

The title is the first 23 characters of the body, with no ellipsis. The summary
starts at character 24. The two lines therefore read as one continuous text
instead of repeating or dropping content.


## Current Status (2026-12-01)

Implemented and deployed:

- iOS Debug build (`com.example.Tweet.debug`, "Tweetd") uses a native URL
  item plus an optional app-generated thumbnail.
- Top-right menu links use `https://t1.www33.shop`.
- Bottom-right button links use `https://dtweet.com`.
- Worker: `5798b6fe-e98d-4f60-a9f1-0840bc8ee685`.
- TweetWeb release on gen8 `tweet1`: versions `1544`, `1546`, `1547`, `1548`,
  `last`; the same `dist` is deployed to Cloudflare.
- av1 nginx: t1 serves HTTPS, HTTP browser links upgrade to HTTPS, and HTTP
  API paths remain proxied for the Worker.
- t1 nginx backups:
  `/etc/nginx/backups/leither-fireshare.before-t1-card-1796095848` and
  `/etc/nginx/backups/leither-fireshare.before-https-1796097747`.

Verified on 2026-12-01:

- `https://t1.www33.shop/` returns HTTP 200.
- `http://t1.www33.shop/getvar?name=mmprovs...` returns HTTP 200. This is
  required for Worker provider discovery.
- Both t1 and dtweet `?card=1` URLs return HTTP 200 with the expected
  `og:title` and `og:description`.
- The `.jpg` preview image endpoint returns HTTP 200, `image/jpeg`, 300x300,
  about 17 KB.
- Sharing from the app produces a card with title, summary, and (when
  available) thumbnail. The user confirmed this after the final image fix.

Still pending:

- `com.example.Tweet` (Release/App Store) has not been rebuilt or installed;
  only the debug build has been validated.
- If WeChat still shows the generic "无法确认该网页的安全性" page, it is a
  domain reputation/filing issue; use "申请恢复访问" or WeChat's external-link
  appeal. The HTTP-encryption warning is addressed by HTTPS.
- The nginx card proxy uses a static Cloudflare IPv4; update it if the
  `dtweet.com` A record changes.

## Final Architecture

```text
iOS top-right menu
  -> https://t1.www33.shop/tweet/{mid}/{authorId}?card=1&v=...&appId=...
  -> nginx on av1 sees card=1
  -> proxies to https://dtweet.com/tweet/...?card=1&v=...&appId=...
  -> Worker returns Open Graph HTML
  -> WeChat renders the card

iOS bottom-right share button
  -> https://dtweet.com/tweet/{mid}/{authorId}?card=1&v=...&appId=...
  -> Worker returns Open Graph HTML
  -> WeChat renders the card
```

Both entry points keep their original domains:

| Entry point | Domain | WeChat behavior |
| --- | --- | --- |
| Top-right menu | `t1.www33.shop` | nginx proxies `card=1` to the dtweet Worker |
| Bottom-right share | `dtweet.com` | Worker serves the OG page directly |

Normal `t1` links without `card=1` still redirect to the fragment route
(`https://t1.www33.shop/#tweet/...`), so existing links are unchanged.

## iOS Share Payload

The final `UIActivityViewController` payload is a native URL item, not a custom
`UIActivityItemSource`:

```swift
[URL(string: shareURL)!, CustomShareImage(image: attachmentPreviewImage)]
```

The URL is the only text item. The image is optional and is used for videos
whose attachment has no `previewMid` (see Thumbnails below).

Key points:

- `buildShareText` can return the URL alone (`urlOnly: true`) or the full text.
- `cardPreview: true` adds `?card=1&v=<unix-seconds>&appId=<app-id>`.
- `v` is a cache buster: WeChat caches cards by URL, and each share must get a
  fresh card after a title or image change.
- `appId` selects the backend used by the Worker. Debug builds use
  `d4lRyhABgqOnqY4bURSm_T-4FZ4`; release builds use
  `heWgeGkeBX2gaENbIBS_Iy1mdTS`.
- `card`, `v`, and `appId` are stripped from the canonical URL used by the
  Open tweet button.
- The top-right menu still builds its original `t1.www33.shop` URL; only its
  `card=1` variant is sent to WeChat.
- The bottom-right button keeps `dtweet.com`.

The native URL item matters. A custom item source whose placeholder item was
full text and whose per-activity item was URL-only produced empty WeChat
messages. A native URL item follows the same path as a browser share and was
stable in testing.

## Worker OG Page

Route:

```text
/tweet/{mid}/{authorId}?card=1&v=...&appId=...
```

Behavior:

1. Read the tweet from the provider selected by `appId`.
2. Build the card text:
   ```js
   const content = (source.tweet.content || "").replace(/\s+/g, " ").trim();
   const cardText = splitCardText(content, 23);
   const title = cardText.title || excerpt(source.tweet.title || "", 100) || "Tweet";
   const description = excerpt(cardText.rest, 240) || "View this tweet on Tweet.";
   ```
3. Select the first attachment. Images use `previewMid || mid`; videos use
   `previewMid` only.
4. Emit OG metadata:
   - `og:title`, `og:description`, `og:image`, `og:image:secure_url`;
   - `twitter:image`, `twitter:card=summary_large_image`.
5. Return a small landing page with:
   - `打开推文` (open the canonical tweet);
   - `分享` (Web Share API, falling back to copying the URL).

The landing page is intentional. An automatic JavaScript or meta redirect
makes WeChat's preview renderer miss the OG tags, producing a title-only card.

`cache-control: no-store` is used for preview pages and images.

## Thumbnails

### Worker path

For image attachments and videos with `previewMid`, the Worker exposes:

```text
/tweet/{mid}/{authorId}/preview-image.jpg?v=...&appId=...
```

The `.jpg` endpoint returns a 300x300 JPEG (about 17 KB). The original
attachment can be a large portrait PNG (for example 558x679, 311 KB), which
WeChat often refuses to display. Resizing to a small square JPEG made the
thumbnail reliable.

The resize uses `wsrv.nl` as an image proxy. This is an external dependency and
should be replaced by a self-hosted resizer if that becomes a concern.

The image URL keeps `appId` so a debug preview does not accidentally fetch the
release backend. It also keeps `v` so WeChat does not reuse an earlier failed
image fetch.

### App path

The app already has a complete video-thumbnail pipeline in
`Sources/Tweet/UIKit/TweetActionBarView.swift`:

- `captureVideoFrameBeforePause` reads the frame from the currently displayed
  `AVPlayer` before the share overlay pauses playback;
- `generateVideoPreviewImage` tries the last-frame cache, the detail player,
  HLS/regular cached players, and finally `AVAssetImageGenerator` at about one
  second or 10% of the duration;
- the result is cropped to 270x270 and stored in `attachmentPreviewImage`.

The Worker cannot run that pipeline. It only sees `previewMid`. For videos
without a poster, the app now attaches `attachmentPreviewImage` as a second
share item, so WeChat can still show a thumbnail.

## WeChat Browser

When a tweet is opened in the WeChat browser, TweetWeb no longer shows the
former confirmation dialogs. The following `confirm` gates were removed:

- `TweetDetail.vue`: "open in default browser";
- `MainPage.vue`: bot verification;
- `UserPage.vue`: bot verification.

The pages now load directly in the WeChat browser. This change was published to
both the gen8 `tweet1` release and the Cloudflare Worker assets.

## Attempts and Dead Ends

These were tried in order; the failures explain the final design.

### 1. Plain app share

Sharing the tweet text plus URL from the app produced a title-only card, or a
card whose title and summary were identical. WeChat used the share payload
instead of fetching the URL.

### 2. `card=1` preview request

The Worker was changed to bypass its crawler whitelist when `?card=1` is
present. This allowed WeChat's in-app browser to receive server-rendered OG
HTML even though its user agent was not in the whitelist.

### 3. Automatic redirect

A 350 ms JavaScript redirect from the preview page to the canonical URL made
the card lose its title. WeChat followed the redirect before reading the OG
tags. The redirect was removed and the preview page became a stable landing
page.

### 4. Title extraction

The tweet's stored `title` field was often unrelated to the body (`Here is the
title`). The Worker moved to body-derived text. A first-sentence rule produced
unpredictable lengths. The final rule is a fixed prefix:

```text
title       = body[0..23]
description = body[23..]
```

No ellipsis is added, so the title and summary join exactly.

### 5. `LPLinkMetadata`

`UIActivityViewController` metadata made WeChat use Apple's title-only metadata
and skip URL fetching. `activityViewControllerLinkMetadata` now returns `nil`
for the share item. Other apps may lose the system link preview, but WeChat gets
the OG card.

### 6. Global URL-only

Sending only the `dtweet.com` URL, with no text or standalone image, produced
the first correct card in testing. This established that WeChat must be forced
to unfurl the URL.

### 7. Conditional URL-only

Returning URL-only for WeChat and full text for other apps, through a custom
`UIActivityItemSource`, produced empty WeChat bubbles. The placeholder item and
the final item disagreed. This approach was abandoned.

### 8. Native URL item

Returning a native `URL` object fixed the empty-bubble problem. The current code
uses a native URL item and optionally appends the app-generated thumbnail.

### 9. Missing `card=1`

After the native URL change, the bottom-right button still sent a bare
`dtweet.com/tweet/...` URL. WeChat received the plain SPA loader, which has no
OG tags, and rendered an empty card. The URL builder now forces
`cardPreview: true` for the action bar.

### 10. Debug backend mismatch

The Worker used only `PREVIEW_APP_ID` (the release app). A debug build's tweet
could be missing from the release backend, producing a 503 and an empty card.
The app now appends `appId`, and the Worker validates and uses it. The image
endpoint keeps `appId` as well.

### 11. t1 fragment route

`t1.www33.shop` originally served `/tweet/...` as a 302 to
`http://t1.www33.shop/#tweet/...`. The server never saw the tweet ID, so it
could only emit a generic `Tweet` title. The fix is an nginx `card=1` branch
that proxies to the dtweet Worker while normal paths keep the fragment
redirect.

The nginx changes live on av1, not in this repository. Backups:

```text
/etc/nginx/backups/leither-fireshare.before-t1-card-1796095848
/etc/nginx/backups/leither-fireshare.before-https-<timestamp>
```

HTTP and HTTPS have different jobs. HTTP must keep proxying `/getvar` and the
other Leither API paths: the Worker uses `http://t1.www33.shop/getvar` for
provider discovery, and an HTTP-to-HTTPS redirect there breaks preview
generation with `Provider discovery: HTTP 301`.

```nginx
# HTTP: browser links upgrade, API remains reachable for the Worker.
location ~ ^/(tweet|author)(/.*)$ {
    if ($arg_card = "1") {
        return 301 https://$host$request_uri;
    }
    return 302 https://$host/#$1$2$is_args$args;
}

location / {
    proxy_pass http://127.0.0.1:4801;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-Proto $scheme;
}

# HTTPS: serve the card page directly; no downgrade back to HTTP.
location ~ ^/(tweet|author)(/.*)$ {
    if ($arg_card = "1") {
        return 418;
    }
    return 302 https://$host/#$1$2$is_args$args;
}

location @dtweet_card {
    # Static IPv4 avoids nginx selecting an unreachable Cloudflare IPv6 edge.
    proxy_pass https://104.21.46.208;
    proxy_http_version 1.1;
    proxy_set_header Host dtweet.com;
    proxy_set_header X-Forwarded-Proto https;
    proxy_ssl_server_name on;
    proxy_ssl_name dtweet.com;
}

error_page 418 = @dtweet_card;
```

### 12. Thumbnail failures

The first symptom was no image at all. The image URL did not retain `appId`,
so debug previews fetched the release backend and could not find the file.
Keeping `appId` fixed that. A second issue was image size: large portrait PNGs
were rejected by WeChat. The `.jpg` endpoint now returns a 300x300 JPEG.

For videos without `previewMid`, the Worker still has no image. The app's own
frame capture is attached as a separate image item as a fallback.

## Final Behavior

- Top-right menu: `t1.www33.shop` card path, proxied to the Worker.
- Bottom-right button: `dtweet.com` card path.
- Both use a native URL item plus an optional app thumbnail.
- WeChat card title is 23 characters; summary continues at character 24.
- Thumbnail is a 300x300 JPEG when `previewMid` exists; otherwise the app's
  captured video frame is shared as an image item.
- The landing page has `打开推文` and `分享`.
- WeChat browser confirmation dialogs are removed.

## Known Limitations

- `t1.www33.shop` now serves cards over HTTPS and no longer downgrades to HTTP.
  The HTTP-specific WeChat warning should be gone. A generic "无法确认该网页的
  安全性" warning can still be a domain reputation/filing issue; appeal it in
  WeChat if it remains.
- The nginx card proxy uses a static Cloudflare IPv4 (`104.21.46.208`). Update
  it if Cloudflare changes the `dtweet.com` A record.
- WeChat does not allow a web page to open its share panel programmatically.
  The `分享` button uses the Web Share API and falls back to copying the URL.
- `LPLinkMetadata` is disabled globally, so non-WeChat share targets may not
  show the system link preview.
- `wsrv.nl` is an external image-resize dependency.
- The top-right menu's `card=1` URL is also used for non-WeChat targets; only
  the card path changes, the domain stays `t1`.
- WeChat caches cards by URL. Every share includes a `v` timestamp; do not
  remove it while testing changes.

## Files Changed

- `Sources/Tweet/UIKit/TweetActionBarView.swift`
- `Sources/Tweet/TweetActionButtonsView.swift`
- `cloudflare/dtweet-worker/src/tweet-preview.js`
- `docs/WECHAT_SHARE_CARD.md`
- TweetWeb:
  - `src/components/TweetDetail.vue`
  - `src/components/MainPage.vue`
  - `src/components/UserPage.vue`
- av1 nginx:
  - `/etc/nginx/sites-enabled/leither-fireshare`

## Repository State

Both repositories use the branch `feature/wechat-rich-share`.

- Tweet-iOS: `d15335dd3 Add WeChat rich share card pipeline` and
  `9ce8ad03 Serve t1 share cards over HTTPS`, plus this document update.
- TweetWeb: `c0cc859 Remove WeChat-only browser confirmation gates`.

The Tweet-iOS working tree still has a pre-existing local change to
`Tweet.xcodeproj/xcshareddata/xcschemes/Tweet.xcscheme`; it is intentionally
not part of the share-card commits.

## Deployment

Worker:

```bash
cd cloudflare/dtweet-worker
npx wrangler deploy
```

TweetWeb:

```bash
cd ../TweetWeb
npm run build
```

Then publish `dist` to gen8 `tweet1` and deploy the same `dist` to the
Cloudflare Worker:

```bash
cd ../Tweet-iOS/cloudflare/dtweet-worker
npx wrangler deploy
```

t1 nginx:

```bash
ssh root@47.245.61.67
nginx -t
systemctl reload nginx
```

## Verification

- `?card=1&v=<new>&appId=<debug-or-release>` returns HTTP 200 with the expected
  `og:title` and `og:description`.
- `og:image` returns HTTP 200, `image/jpeg`, about 17 KB, 300x300.
- `t1` normal `/tweet/...` still returns 302 to the fragment route.
- `t1` `?card=1` returns the same OG HTML as dtweet.
- Sharing from the bottom-right button to WeChat produces a card with title,
  summary, and (when available) thumbnail.
- Sharing from the top-right menu keeps the `t1` domain and produces the same
  card.
- Opening a card shows the landing page; `打开推文` loads TweetWeb without the
  former WeChat confirmation dialog.
