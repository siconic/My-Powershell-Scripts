// Logic test for content.js and content-main.js. See test.html.
(async function () {
    "use strict";
    const results = document.getElementById("results");
    let passed = 0;
    let failed = 0;
    function check(name, condition, detail = "") {
        const li = document.createElement("li");
        li.className = condition ? "pass" : "fail";
        li.textContent = `${condition ? "PASS" : "FAIL"} - ${name}${detail ? ` (${detail})` : ""}`;
        results.appendChild(li);
        if (condition) passed++; else failed++;
    }
    const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

    // ---- Fake player --------------------------------------------------
    const fixture = document.getElementById("fixture");
    const player = document.createElement("div");
    player.id = "movie_player";
    const video = document.createElement("video");
    video.className = "html5-main-video";
    const state = { duration: 600, time: 10, rate: 1, muted: false, seeks: [] };
    Object.defineProperty(video, "duration", { get: () => state.duration });
    Object.defineProperty(video, "currentTime", {
        get: () => state.time,
        set: (v) => { state.time = v; state.seeks.push(v); },
    });
    Object.defineProperty(video, "playbackRate", {
        get: () => state.rate,
        set: (v) => { state.rate = v; video.dispatchEvent(new Event("ratechange")); },
    });
    Object.defineProperty(video, "muted", { get: () => state.muted, set: (v) => { state.muted = v; } });
    player.appendChild(video);

    const skip = document.createElement("button");
    skip.className = "ytp-skip-ad-button";
    skip.textContent = "Skip";
    skip.style.display = "none";            // hidden until the skip time, like YouTube
    const skipClicks = [];
    skip.addEventListener("click", (e) => skipClicks.push(e.isTrusted));
    // As on YouTube, the Skip button sits inside .video-ads, which content.css
    // makes transparent during ads. It must still be clickable.
    const adLayer = document.createElement("div");
    adLayer.className = "video-ads ytp-ad-module";
    adLayer.appendChild(skip);
    player.appendChild(adLayer);
    fixture.appendChild(player);

    function durationChange(duration, time) {
        state.duration = duration;
        state.time = time;
        video.dispatchEvent(new Event("durationchange"));
    }

    await sleep(400);

    // ---- 1. Content video: nothing touched ------------------------------
    check("No ad: speed untouched", state.rate === 1, `rate ${state.rate}`);
    check("No ad: not muted", state.muted === false);
    check("No ad: no seek", state.seeks.length === 0);

    // ---- 2. Player says ad, element still holds the content video -------
    player.classList.add("ad-showing");
    await sleep(400);
    check("Ad class set but content still loaded: no seek of the content video",
        state.seeks.length === 0, `seeks ${JSON.stringify(state.seeks)}`);
    check("Ad starts: muted at once, before the ad has loaded", state.muted === true);
    check("Ad starts: video picture hidden by CSS", getComputedStyle(video).opacity === "0");
    check("Ad starts: ad layer (countdown, Skip) hidden by CSS", getComputedStyle(adLayer).opacity === "0");

    // ---- 3. First ad loads (15 s) ---------------------------------------
    durationChange(15, 0);
    await sleep(400);
    check("Ad 1: played at 16x", state.rate === 16, `rate ${state.rate}`);
    check("Ad 1: muted", state.muted === true);
    check("Ad 1: seeked to the end", state.time === 15, `time ${state.time}`);

    // ---- 4. Skip button appears -----------------------------------------
    skip.style.display = "";
    player.setAttribute("data-x", "1");     // any mutation triggers a scan
    video.dispatchEvent(new Event("playing"));
    await sleep(600);
    check("Skip button clicked once", skipClicks.length === 1, `clicks ${skipClicks.length}`);
    check("Skip click seen by the page listener as isTrusted = true", skipClicks[0] === true);
    skip.style.display = "none";

    // ---- 5. YouTube resets speed during the ad ---------------------------
    state.rate = 1;
    video.dispatchEvent(new Event("ratechange"));
    check("Speed reset by YouTube is set back to 16x at once", state.rate === 16, `rate ${state.rate}`);

    // ---- 6. Second ad in the break, same length ---------------------------
    durationChange(15, 0.2);
    await sleep(400);
    check("Ad 2 (same length) seeked to the end", state.time === 15, `time ${state.time}`);

    // ---- 7. Repeated scans during one ad do not count again --------------
    for (let i = 0; i < 5; i++) {
        player.setAttribute("data-x", String(i + 2));
        await sleep(80);
    }
    await sleep(300);

    // ---- 8. Break ends --------------------------------------------------
    player.classList.remove("ad-showing");
    durationChange(600, 10);
    await sleep(400);
    check("After the break: speed restored to 1x", state.rate === 1, `rate ${state.rate}`);
    check("After the break: mute restored", state.muted === false);
    check("After the break: video picture shown again", getComputedStyle(video).opacity === "1");

    flushCounters();   // global in content.js
    await sleep(50);
    check("Counted 2 ads (not one per scan)", window.__storage.adsBlocked === 2,
        `adsBlocked ${window.__storage.adsBlocked}`);
    check("Time saved = remaining ad time (15 + 14.8 s)",
        Math.abs(window.__storage.secondsSaved - 29.8) < 0.01, `secondsSaved ${window.__storage.secondsSaved}`);

    // ---- 9. Counters add to stored totals (second tab) -------------------
    window.__storage.adsBlocked = 10;
    addToCounters(1, 5);
    flushCounters();
    await sleep(50);
    check("Flush adds to the stored total instead of overwriting it",
        window.__storage.adsBlocked === 11, `adsBlocked ${window.__storage.adsBlocked}`);

    // ---- 10. Pause switch ------------------------------------------------
    const banner = document.createElement("ytd-display-ad-renderer");
    banner.textContent = "banner ad";
    fixture.appendChild(banner);
    check("Enabled: banner hidden by CSS", getComputedStyle(banner).display === "none");
    chrome.storage.local.set({ enabled: false });
    await sleep(50);
    check("Paused: yab-paused class on <html>", document.documentElement.classList.contains("yab-paused"));
    check("Paused: banner shown again", getComputedStyle(banner).display !== "none");
    player.classList.add("ad-showing");
    durationChange(20, 0);
    await sleep(400);
    check("Paused: ad not touched", state.rate === 1 && state.time === 0, `rate ${state.rate}, time ${state.time}`);
    check("Paused: ad picture not hidden", getComputedStyle(video).opacity === "1");
    check("Paused: not muted", state.muted === false);
    player.classList.remove("ad-showing");
    chrome.storage.local.set({ enabled: true });
    await sleep(50);

    // ---- 11. Listener wrapping -----------------------------------------
    const target = document.createElement("div");
    fixture.appendChild(target);
    const calls = [];
    const fn = (e) => calls.push(e.type);
    target.addEventListener("click", fn);
    target.addEventListener("mousedown", fn);
    target.removeEventListener("click", fn);
    target.dispatchEvent(new MouseEvent("click"));
    target.dispatchEvent(new MouseEvent("mousedown"));
    check("removeEventListener works when one function is used for two types",
        JSON.stringify(calls) === '["mousedown"]', JSON.stringify(calls));

    const forged = [];
    target.addEventListener("click", (e) => forged.push(e.isTrusted));
    const fake = new MouseEvent("click");
    Object.defineProperty(fake, "__simulatedTrusted", { value: true });
    target.dispatchEvent(fake);
    check("A page script cannot mark its own event as trusted", forged[0] === false);

    const other = [];
    target.addEventListener("keydown", (e) => other.push(e));
    const kd = new KeyboardEvent("keydown");
    target.dispatchEvent(kd);
    check("Other event types are not wrapped (listener gets the real event)", other[0] === kd);

    // ---- 12. Forged message cannot raise counters -----------------------
    const before = window.__storage.adsBlocked;
    window.postMessage({ type: "YT_AD_BLOCKER_COUNT_INCREMENT" }, "*");
    window.postMessage({ source: "yt-ad-blocker", type: "scan", ad: false }, "*");
    await sleep(2300);
    check("Messages from the page do not change the counter", window.__storage.adsBlocked === before);

    const summary = document.getElementById("summary");
    summary.textContent = `${passed} passed, ${failed} failed`;
    summary.className = failed ? "fail" : "pass";
    window.__testResult = { passed, failed };
})();
