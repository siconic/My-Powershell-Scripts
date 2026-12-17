// Stub of chrome.storage.local and chrome.storage.onChanged, loaded before content.js.
(function () {
    "use strict";
    const data = {};
    const listeners = [];
    window.__storage = data;
    window.chrome = {
        storage: {
            local: {
                get(keys, callback) {
                    const result = {};
                    for (const key of [].concat(keys)) if (key in data) result[key] = data[key];
                    setTimeout(() => callback(result), 0);
                },
                set(values) {
                    const changes = {};
                    for (const [key, value] of Object.entries(values)) {
                        changes[key] = { oldValue: data[key], newValue: value };
                        data[key] = value;
                    }
                    setTimeout(() => listeners.forEach((fn) => fn(changes, "local")), 0);
                },
            },
            onChanged: { addListener(fn) { listeners.push(fn); } },
        },
    };
})();
