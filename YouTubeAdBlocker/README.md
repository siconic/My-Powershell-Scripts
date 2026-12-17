# YouTube Ad Blocker (fixed)

A Chrome and Firefox extension (Manifest V3) that skips YouTube video ads
and hides banner, feed and overlay ads.

This is a corrected copy of
[iqbal-rashed/youtube-ad-blocker](https://github.com/iqbal-rashed/youtube-ad-blocker)
(commit `a50257e`, December 2026) by Rashed Iqbal. The original README
states the MIT licence; the original repository has no LICENSE file.

## How it works

| File | Runs in | Does |
|---|---|---|
| `content.js` | Extension's isolated world, `document_start` | Watches the player. During an ad: 16x speed, mute, seek to the end, ask `content-main.js` to click Skip. Restores speed and mute after the break. Keeps the counters. |
| `content-main.js` | YouTube's page context (`MAIN` world), `document_start` | Calls `movie_player.skipAd()` and clicks the visible Skip or Close button. Its click events reach YouTube's listeners with `isTrusted` reading true (YouTube ignores script clicks otherwise). |
| `content.css` | Page | Hides banner, feed and overlay ads while the extension is not paused. |
| `popup.html`, `popup.js` | Toolbar popup | On/off switch, ads skipped, time saved, Refresh Tab, Reset Counters. |

The only permission is `storage`. Nothing is sent anywhere.

## What changed from the original

| # | Problem in the original | Fix |
|---|---|---|
| 1 | Close buttons of ad dialogs were never clicked (`simulateRealClick` was an empty stub). | The MAIN-world script clicks them. |
| 2 | Pausing in the popup did not stop the CSS hiding. | All CSS rules are scoped to `html:not(.yab-paused)`; `content.js` sets the class. |
| 3 | One ad was counted once per skip attempt; "time saved" was count x 15 s. | One count per ad (new duration, or time jumping back = next ad). Time saved is the ad time that was actually skipped. |
| 4 | Two YouTube tabs overwrote each other's counter. | Each tab adds its new counts to the stored total. |
| 5 | `removeEventListener` lost wrappers when one function was added for several event types. | Wrappers are kept per listener, type and capture flag. |
| 6 | Every event listener on YouTube was wrapped. | Only `pointerdown`, `mousedown`, `pointerup`, `mouseup` and `click` are wrapped. |
| 7 | Any page script could mark its own event as trusted (`__simulatedTrusted` property). | Own events are tracked in a private `WeakSet`. |
| 8 | Any page script could make the extension click any element (selectors came in the message) or raise the counter (`postMessage(..., "*")`). | Selectors are fixed in the MAIN-world script; messages carry only an action; counting happens only in the isolated script. |
| 9 | Speed and mute were never restored after the ad. | Restored to the values from before the break. |
| 10 | A race could seek the content video to its end when the player switched to "ad" before the ad had loaded. | Nothing is done while the video still has the content video's duration. |
| 11 | The observer missed the player's class changes and stayed on `document.body` on pages without a player. | Watches the player (class changes too) once it exists, plus media events and YouTube's `yt-navigate-finish`. |
| 12 | `.ytp-ad-player-overlay` was hidden; in older layouts the Skip button is inside it, so it could not be clicked. | Not hidden. |
| 13 | The popup loaded Google Fonts from the internet. | System fonts. |
| 14 | Debug messages on every check filled the console. | `DEBUG = false` at the top of each script. |
| 15 | Embedded players (iframes, youtube-nocookie.com) were not covered. | `all_frames` and youtube-nocookie.com added. |
| 16 | The Firefox add-on id was the original author's. | Own id `yt-ad-blocker-fixed@localhost`; minimum Firefox 128 (`MAIN` world support). |
| 17 | (1.2) The ad was visible and audible for a moment before it was skipped. | During an ad, CSS makes the video, the ad layer and the player controls transparent (black player), from the moment YouTube sets the `ad-showing` class. The sound is muted as soon as the ad starts, and the start and end of an ad are handled at once instead of after the 50 ms delay. |

## Install

**Chrome / Edge:** open `chrome://extensions`, turn on Developer mode,
click **Load unpacked** and select this folder. Reload open YouTube tabs.

**Firefox:** see the next section.

## Firefox

The same files work in Firefox 128 and later (`MAIN` world content
scripts need 128). `Build-FirefoxXpi.ps1` packages them as an add-on file:

```powershell
.\Build-FirefoxXpi.ps1
```

It writes `dist\youtube-ad-blocker-fixed-<version>.xpi` (manifest at the
root, forward-slash paths; `Compress-Archive` in Windows PowerShell 5.1
writes backslashes, which Firefox rejects).

Release Firefox only installs add-ons signed by Mozilla. Three ways to use
the `.xpi`:

| Way | Stays after restart | What to do |
|---|---|---|
| Temporary add-on | No | `about:debugging#/runtime/this-firefox` > **Load Temporary Add-on...** > select the `.xpi` (or `manifest.json`). |
| Self-signed through Mozilla (unlisted) | Yes | Sign in at addons.mozilla.org, open the Developer Hub, **Submit a New Add-on**, choose **On your own**, upload the `.xpi`. Mozilla's automatic review signs it and you download the signed `.xpi`; open it in Firefox to install. It is not listed publicly. |
| Firefox Developer Edition or Nightly | Yes | Set `xpinstall.signatures.required` to `false` in `about:config`, then open the unsigned `.xpi`. Release Firefox ignores this setting. |

For a new upload, raise `version` in `manifest.json` first: Mozilla does
not accept the same version twice.

## Tests

`tests/test.html` runs `content-main.js` and `content.js` against a fake
player with a stubbed `<video>` and stubbed `chrome.storage`. Serve the
folder first (run from the folder that contains `YouTubeAdBlocker`):

```powershell
python -m http.server 8766 --bind 127.0.0.1 --directory "YouTubeAdBlocker"
```

Then open `http://127.0.0.1:8766/tests/test.html`.

Test status (December 16, 2026):

| Part | How it was checked | Result |
|---|---|---|
| `content.js`, `content-main.js`, `content.css` | `tests/test.html` in a browser (fake player) | 30 of 30 checks pass |
| `dist\youtube-ad-blocker-fixed-1.1.xpi` | Installed as a temporary add-on in Firefox 162 (throwaway profile, remote debugging protocol) | Accepted, id `yt-ad-blocker-fixed@localhost` |
| Version 1.1 in Firefox Developer Edition on real YouTube ads | Used by the owner | Ads skipped, but each was visible for a moment (fixed in 1.2) |
| Version 1.2 in Firefox Developer Edition on real YouTube ads | Used by the owner | Works; ads no longer visible before the skip |
| Extension in Chrome or Firefox on real YouTube ads | Not done | Not tested |
| `popup.html`, `popup.js` | Not done | Not tested |

## Limits

- Everything depends on YouTube's current class names (`ad-showing`,
  `ytp-skip-ad-button` and others). When YouTube renames them, that part
  stops working without an error.
- Ads that are part of the video stream itself (server-side inserted)
  cannot be detected this way.
- YouTube can detect that `addEventListener` was replaced and respond to
  it, for example with its ad-blocker warning.
- Using an ad blocker can be against YouTube's terms of service.
