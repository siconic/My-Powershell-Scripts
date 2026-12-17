// popup.js - on/off switch, counters, refresh and reset.
//
// Changes from the original:
// - "Time saved" shows the measured ad time that was skipped
//   (secondsSaved, written by content.js), not count x 15 s.
// - Reset Counters button.
"use strict";

const enableToggle = document.getElementById("enableToggle");
const statusDot = document.getElementById("statusDot");
const stateText = document.getElementById("stateText");
const adsBlockedCount = document.getElementById("adsBlockedCount");
const timeSavedCount = document.getElementById("timeSavedCount");
const refreshTabBtn = document.getElementById("refreshTabBtn");
const resetStatsBtn = document.getElementById("resetStatsBtn");
const versionText = document.getElementById("version");

const numberFormat = new Intl.NumberFormat();

function showEnabled(isEnabled) {
    enableToggle.checked = isEnabled;
    statusDot.classList.toggle("inactive", !isEnabled);
    stateText.textContent = isEnabled ? "Active" : "Paused";
}

function showAdsBlocked(count) {
    adsBlockedCount.textContent = numberFormat.format(count || 0);
}

function showTimeSaved(seconds) {
    const total = Math.round(seconds || 0);
    const h = Math.floor(total / 3600);
    const m = Math.floor((total % 3600) / 60);
    const s = total % 60;
    if (h > 0) timeSavedCount.textContent = `${h}h ${m}m`;
    else if (m > 0) timeSavedCount.textContent = `${m}m ${s}s`;
    else timeSavedCount.textContent = `${s}s`;
}

chrome.storage.local.get(["enabled", "adsBlocked", "secondsSaved"], (result) => {
    showEnabled(result.enabled !== false);
    showAdsBlocked(result.adsBlocked);
    showTimeSaved(result.secondsSaved);
});

versionText.textContent = chrome.runtime.getManifest().version;

enableToggle.addEventListener("change", () => {
    chrome.storage.local.set({ enabled: enableToggle.checked });
    showEnabled(enableToggle.checked);
});

chrome.storage.onChanged.addListener((changes, area) => {
    if (area !== "local") return;
    if (changes.adsBlocked) showAdsBlocked(changes.adsBlocked.newValue);
    if (changes.secondsSaved) showTimeSaved(changes.secondsSaved.newValue);
    if (changes.enabled) showEnabled(changes.enabled.newValue !== false);
});

resetStatsBtn.addEventListener("click", () => {
    chrome.storage.local.set({ adsBlocked: 0, secondsSaved: 0 });
});

refreshTabBtn.addEventListener("click", () => {
    chrome.tabs.query({ active: true, currentWindow: true }, (tabs) => {
        if (tabs && tabs[0]) chrome.tabs.reload(tabs[0].id);
    });
});
