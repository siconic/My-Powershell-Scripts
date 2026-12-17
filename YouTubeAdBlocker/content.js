// content.js - isolated content script, runs at document_start.
//
// Job: notice when YouTube plays an ad, play it at 16x muted and seek it to
// the end, ask content-main.js to click Skip/Close, restore speed and mute
// afterwards, and keep the counters.
//
// Changes from the original:
// - Pausing in the popup also stops the CSS hiding (class on <html>).
// - Speed and mute are put back to what they were when the ad ended.
// - Each ad is counted once (the original counted every skip attempt).
// - "Time saved" is the real remaining ad time at the moment of skipping.
// - Counters are added to the stored totals, so several YouTube tabs no
//   longer overwrite each other's counts.
// - The content video is never seeked: an ad is only handled once the
//   <video> element holds something other than the content video.
// - The observer follows the player (YouTube is a single-page app) and
//   also reacts to the player's class changes and to media events.
// - Counting happens only here, from what this script sees; page scripts
//   cannot raise the counters with postMessage.
// - 1.2: the sound is muted as soon as the ad starts, and a change of the
//   player's ad state is handled at once instead of after the 50 ms delay.
//   (content.css hides the ad picture during that time.)
"use strict";

const DEBUG = false;
const log = (...args) => { if (DEBUG) console.log("[YT Ad Blocker]", ...args); };

const MESSAGE_SOURCE = "yt-ad-blocker";
const PAUSED_CLASS = "yab-paused";
const AD_RATE = 16;                 // Chrome's highest allowed playbackRate
const SCAN_DELAY_MS = 50;
const SCAN_MESSAGE_GAP_MS = 250;
const FLUSH_DELAY_MS = 2000;
const OVERLAY_SELECTOR =
    ".ytp-ad-overlay-container, .ytp-ad-text-overlay, .ytp-ad-image-overlay, .ytp-ad-overlay-slot";

let enabled = true;
let observer = null;
let observedNode = null;
let scanTimer = null;
let lastScanMessage = 0;

// State of the ad break currently playing, or null.
//   saved:        speed and mute of the video before the break
//   lastDuration: duration of the ad last counted
//   lastTime:     currentTime at the previous check (a jump back = next ad)
let adBreak = null;

// What the <video> held the last time no ad was playing.
let contentDuration = NaN;

const countedOverlays = new WeakSet();
const pending = { adsBlocked: 0, secondsSaved: 0 };
let flushTimer = null;

// ---- Settings and counters ----------------------------------------------

function applyEnabled(value) {
    enabled = value;
    document.documentElement.classList.toggle(PAUSED_CLASS, !enabled);
    if (enabled) {
        scheduleScan();
    } else {
        endAdBreak(getVideo());
        clearTimeout(scanTimer);
    }
}

function addToCounters(ads, seconds) {
    pending.adsBlocked += ads;
    pending.secondsSaved += seconds;
    clearTimeout(flushTimer);
    flushTimer = setTimeout(flushCounters, FLUSH_DELAY_MS);
}

function flushCounters() {
    const ads = pending.adsBlocked;
    const seconds = pending.secondsSaved;
    if (ads === 0 && seconds === 0) return;
    pending.adsBlocked = 0;
    pending.secondsSaved = 0;
    chrome.storage.local.get(["adsBlocked", "secondsSaved"], (stored) => {
        chrome.storage.local.set({
            adsBlocked: (stored.adsBlocked || 0) + ads,
            secondsSaved: Math.round(((stored.secondsSaved || 0) + seconds) * 10) / 10,
        });
    });
}

// ---- Page helpers --------------------------------------------------------

function getPlayer() {
    return document.getElementById("movie_player");
}

function getVideo() {
    const player = getPlayer();
    return (player && player.querySelector("video.html5-main-video")) ||
        document.querySelector("video.html5-main-video");
}

function isAdShowing(player) {
    return !!player && (player.classList.contains("ad-showing") || player.classList.contains("ad-interrupting"));
}

function hasFiniteDuration(video) {
    return !!video && Number.isFinite(video.duration) && video.duration > 0;
}

// ---- Ad handling ---------------------------------------------------------

function startAdBreak(video) {
    const rate = video ? video.playbackRate : 1;
    adBreak = {
        saved: {
            muted: video ? video.muted : false,
            rate: rate === AD_RATE ? 1 : rate,
        },
        lastDuration: NaN,
        lastTime: NaN,
    };
    // Mute at once: the ad's first sound must not be heard while the ad
    // loads. Muting the content video for a moment is harmless, and
    // endAdBreak() restores the setting. Speed and seek wait for the ad.
    if (video && !video.muted) video.muted = true;
    log("Ad break started", adBreak.saved);
}

function endAdBreak(video) {
    if (!adBreak) return;
    if (video) {
        if (video.playbackRate === AD_RATE) video.playbackRate = adBreak.saved.rate;
        video.muted = adBreak.saved.muted;
    }
    log("Ad break ended, restored", adBreak.saved);
    adBreak = null;
}

function speedThroughAd(video) {
    if (!hasFiniteDuration(video)) return;

    // Right after the player switches to "ad-showing" the element can still
    // hold the content video. Do nothing until the ad has loaded.
    if (Math.abs(video.duration - contentDuration) < 0.5) return;

    const isNextAd = video.duration !== adBreak.lastDuration ||
        (Number.isFinite(adBreak.lastTime) && video.currentTime < adBreak.lastTime - 1);
    if (isNextAd) {
        const remaining = Math.max(0, video.duration - video.currentTime);
        adBreak.lastDuration = video.duration;
        addToCounters(1, remaining);
        log(`Ad of ${video.duration.toFixed(1)} s, skipping ${remaining.toFixed(1)} s`);
    }

    if (!video.muted) video.muted = true;
    if (video.playbackRate !== AD_RATE) video.playbackRate = AD_RATE;
    if (video.currentTime < video.duration - 0.1) video.currentTime = video.duration;
    adBreak.lastTime = video.currentTime;
}

function countOverlays() {
    for (const el of document.querySelectorAll(OVERLAY_SELECTOR)) {
        if (!countedOverlays.has(el) && el.childElementCount > 0) {
            countedOverlays.add(el);
            addToCounters(1, 0);
        }
    }
}

function sendScan(adNow) {
    const now = Date.now();
    if (now - lastScanMessage < SCAN_MESSAGE_GAP_MS) {
        scheduleScan(SCAN_MESSAGE_GAP_MS);   // make sure a last scan follows
        return;
    }
    lastScanMessage = now;
    window.postMessage({ source: MESSAGE_SOURCE, type: "scan", ad: adNow }, location.origin);
}

function scan() {
    if (!enabled) return;
    try {
        const player = getPlayer();
        followPlayer(player);
        const video = getVideo();
        const adNow = isAdShowing(player);

        if (adNow && !adBreak) startAdBreak(video);
        if (!adNow && adBreak) endAdBreak(video);
        if (!adNow && hasFiniteDuration(video)) contentDuration = video.duration;

        if (adNow) speedThroughAd(video);
        countOverlays();
        sendScan(adNow);
    } catch (err) {
        log("Scan failed:", err);
    }
}

function scheduleScan(delay = SCAN_DELAY_MS) {
    if (!enabled) return;
    clearTimeout(scanTimer);
    scanTimer = setTimeout(scan, delay);
}

// ---- Watching the page ---------------------------------------------------

// Watch the player once it exists; until then watch the body for it.
function followPlayer(player) {
    const target = player || document.body;
    if (!target || target === observedNode) return;
    if (observer) observer.disconnect();
    observer = new MutationObserver(() => {
        // Start or end of an ad: act now. Anything else: wait for the page to settle.
        if (isAdShowing(getPlayer()) !== (adBreak !== null)) scan();
        else scheduleScan();
    });
    observer.observe(target, player
        ? { childList: true, subtree: true, attributes: true, attributeFilter: ["class"] }
        : { childList: true, subtree: true });
    observedNode = target;
    log("Observing", target);
}

function onMediaEvent(event) {
    if (!enabled || !(event.target instanceof HTMLVideoElement)) return;
    if (event.type === "ratechange" && adBreak && isAdShowing(getPlayer()) &&
        event.target.playbackRate !== AD_RATE && hasFiniteDuration(event.target) &&
        Math.abs(event.target.duration - contentDuration) >= 0.5) {
        // YouTube resets the speed during ads; set it back straight away.
        event.target.playbackRate = AD_RATE;
        return;
    }
    scheduleScan();
}

function start() {
    // Media events do not bubble, but capture listeners on document see them.
    for (const type of ["loadedmetadata", "durationchange", "playing", "ratechange"]) {
        document.addEventListener(type, onMediaEvent, true);
    }
    document.addEventListener("yt-navigate-finish", () => scheduleScan(), true);
    window.addEventListener("pagehide", flushCounters);

    chrome.storage.onChanged.addListener((changes, area) => {
        if (area === "local" && changes.enabled) applyEnabled(changes.enabled.newValue !== false);
    });

    chrome.storage.local.get(["enabled"], (result) => {
        applyEnabled(result.enabled !== false);
    });

    if (document.readyState === "loading") {
        document.addEventListener("DOMContentLoaded", () => scheduleScan(), { once: true });
    }
}

start();
