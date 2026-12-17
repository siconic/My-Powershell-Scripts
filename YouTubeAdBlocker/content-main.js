// content-main.js - runs in YouTube's own page context ("MAIN" world) at document_start.
//
// Job: click YouTube's Skip and Close buttons when content.js asks for it.
// YouTube ignores script clicks whose event.isTrusted is false, so this
// script wraps the page's pointer/mouse/click listeners and, only for the
// events this script dispatched itself, hands the listener a view of the
// event whose isTrusted reads true.
//
// Changes from the original:
// - Only the 5 event types this script dispatches are wrapped; every other
//   listener on the page is passed through untouched.
// - Our own events are recognised by a private WeakSet, not by a property
//   that any page script could set.
// - removeEventListener finds the right wrapper per listener, type and
//   capture flag (the original lost wrappers when one function was added
//   for more than one event type).
// - The button selectors are fixed here. Messages only carry an action, so
//   a page script cannot make this script click an element of its choice.
// - The video handling (16x, mute, seek) moved to content.js.
(function () {
    "use strict";

    const DEBUG = false;
    const log = (...args) => { if (DEBUG) console.log("[YT Ad Blocker - Main]", ...args); };

    const MESSAGE_SOURCE = "yt-ad-blocker";

    const SKIP_SELECTORS = [
        "button.ytp-skip-ad-button",
        ".ytp-skip-ad button",
        "button.ytp-ad-skip-button-modern",
        ".ytp-ad-skip-button-slot button",
        ".ytp-ad-skip-button-container button",
        "button.ytp-ad-skip-button",
        ".ytp-ad-skip-ad-slot button",
        ".ytp-ad-survey-player-overlay-skip-or-preview button",
    ];

    const DISMISS_SELECTORS = [
        "button.ytp-ad-overlay-close-button",
        ".ytp-ad-feedback-dialog-close-button",
        ".ytp-ad-survey-player-overlay-close-button",
        ".ytp-ad-action-interstitial-close-button",
    ];

    // ---- isTrusted view for our own events -------------------------------

    const WRAPPED_TYPES = new Set(["pointerdown", "mousedown", "pointerup", "mouseup", "click"]);
    const ourEvents = new WeakSet();
    const eventViews = new WeakMap();   // event -> Proxy (one per event, shared by all listeners)
    const wrappers = new WeakMap();     // listener -> Map("type|capture" -> wrapper)

    const nativeAdd = EventTarget.prototype.addEventListener;
    const nativeRemove = EventTarget.prototype.removeEventListener;

    function trustedView(event) {
        let view = eventViews.get(event);
        if (!view) {
            view = new Proxy(event, {
                get(target, prop) {
                    if (prop === "isTrusted") return true;
                    const value = Reflect.get(target, prop);
                    return typeof value === "function" ? value.bind(target) : value;
                },
            });
            eventViews.set(event, view);
        }
        return view;
    }

    function wrapperKey(type, options) {
        const capture = typeof options === "boolean" ? options : !!(options && options.capture);
        return `${type}|${capture}`;
    }

    function getWrapper(listener, key, create) {
        let byKey = wrappers.get(listener);
        if (!byKey) {
            if (!create) return null;
            byKey = new Map();
            wrappers.set(listener, byKey);
        }
        let wrapper = byKey.get(key);
        if (!wrapper && create) {
            wrapper = function (event) {
                const arg = ourEvents.has(event) ? trustedView(event) : event;
                return typeof listener === "function"
                    ? listener.call(this, arg)
                    : listener.handleEvent(arg);
            };
            byKey.set(key, wrapper);
        }
        return wrapper || null;
    }

    function isWrappable(type, listener) {
        return WRAPPED_TYPES.has(type) && listener &&
            (typeof listener === "function" || typeof listener === "object");
    }

    try {
        EventTarget.prototype.addEventListener = function (type, listener, options) {
            if (!isWrappable(type, listener)) return nativeAdd.call(this, type, listener, options);
            return nativeAdd.call(this, type, getWrapper(listener, wrapperKey(type, options), true), options);
        };
        EventTarget.prototype.removeEventListener = function (type, listener, options) {
            if (!isWrappable(type, listener)) return nativeRemove.call(this, type, listener, options);
            const wrapper = getWrapper(listener, wrapperKey(type, options), false);
            return nativeRemove.call(this, type, wrapper || listener, options);
        };
    } catch (err) {
        console.warn("[YT Ad Blocker - Main] Could not wrap event listeners:", err);
    }

    // ---- Clicking --------------------------------------------------------

    const lastClicked = new WeakMap();  // element -> time, so one button is clicked at most once a second

    function isVisible(el) {
        const rect = el.getBoundingClientRect();
        if (rect.width === 0 || rect.height === 0) return false;
        const style = getComputedStyle(el);
        return style.visibility !== "hidden" && style.display !== "none";
    }

    function clickLikeUser(el) {
        const now = Date.now();
        if (now - (lastClicked.get(el) || 0) < 1000) return false;
        lastClicked.set(el, now);

        const rect = el.getBoundingClientRect();
        const x = rect.left + rect.width / 2;
        const y = rect.top + rect.height / 2;
        const base = {
            bubbles: true, cancelable: true, composed: true, view: window,
            clientX: x, clientY: y, screenX: x, screenY: y, button: 0,
        };
        const sequence = [
            [PointerEvent, "pointerdown", 1],
            [MouseEvent, "mousedown", 1],
            [PointerEvent, "pointerup", 0],
            [MouseEvent, "mouseup", 0],
            [MouseEvent, "click", 0],
        ];
        for (const [EventClass, type, buttons] of sequence) {
            try {
                const extra = EventClass === PointerEvent ? { pointerId: 1, pointerType: "mouse", isPrimary: true } : {};
                const evt = new EventClass(type, { ...base, ...extra, buttons });
                ourEvents.add(evt);
                el.dispatchEvent(evt);
            } catch (err) {
                log(`Dispatch of ${type} failed:`, err);
            }
        }
        log("Clicked", el);
        return true;
    }

    function clickFirstVisible(selectors) {
        for (const selector of selectors) {
            for (const el of document.querySelectorAll(selector)) {
                if (isVisible(el)) return clickLikeUser(el);
            }
        }
        return false;
    }

    function trySkip() {
        const player = document.getElementById("movie_player");
        if (player && typeof player.skipAd === "function") {
            try {
                player.skipAd();
                log("Called movie_player.skipAd()");
            } catch (err) {
                log("movie_player.skipAd() failed:", err);
            }
        }
        // Click as well: skipAd() does not report failure when the ad
        // cannot be skipped yet, so the return value cannot be trusted.
        clickFirstVisible(SKIP_SELECTORS);
    }

    window.addEventListener("message", (event) => {
        if (event.source !== window) return;
        const msg = event.data;
        if (!msg || msg.source !== MESSAGE_SOURCE || msg.type !== "scan") return;
        if (msg.ad === true) trySkip();
        clickFirstVisible(DISMISS_SELECTORS);
    });

    log("Ready");
})();
