"""Christmas Wish List - a small Flask site.

People create an account, log in, paste links to gifts they want, and share
one personal link so family and friends can view the list. An admin portal
lists accounts, deletes unwanted ones, opens or closes sign-ups, and shows
the bot-trap log.

Commands:
    python app.py serve [--host 0.0.0.0] [--port 8080] [--dev]
    python app.py create-admin <username>
    python app.py reset-password <username>
"""

import argparse
import getpass
import hashlib
import hmac
import os
import re
import secrets
import sqlite3
import sys
import threading
import time
from collections import defaultdict, deque
from datetime import datetime, timedelta, timezone
from functools import wraps
from urllib.parse import urlparse

from flask import (Flask, abort, flash, g, redirect, render_template, request,
                   session, url_for)
from werkzeug.middleware.proxy_fix import ProxyFix
from werkzeug.security import check_password_hash, generate_password_hash

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
DATA_DIR = os.environ.get("WISHLIST_DATA_DIR") or os.path.join(BASE_DIR, "instance")
DB_PATH = os.path.join(DATA_DIR, "wishlist.db")

MAX_ITEMS_PER_USER = 100
MIN_FORM_SECONDS = 3            # humans take longer than this to fill in sign-up
MAX_FORM_SECONDS = 2 * 60 * 60  # sign-up form expires after two hours
USERNAME_RE = re.compile(r"^[A-Za-z0-9_.-]{3,30}$")

SCHEMA = """
CREATE TABLE IF NOT EXISTS users (
    id            INTEGER PRIMARY KEY AUTOINCREMENT,
    username      TEXT NOT NULL UNIQUE COLLATE NOCASE,
    display_name  TEXT NOT NULL,
    password_hash TEXT NOT NULL,
    share_token   TEXT NOT NULL UNIQUE,
    is_admin      INTEGER NOT NULL DEFAULT 0,
    created_at    TEXT NOT NULL,
    created_ip    TEXT,
    last_login_at TEXT
);
CREATE TABLE IF NOT EXISTS items (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    user_id    INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    url        TEXT NOT NULL,
    title      TEXT,
    note       TEXT,
    created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_items_user ON items(user_id);
CREATE TABLE IF NOT EXISTS bot_events (
    id         INTEGER PRIMARY KEY AUTOINCREMENT,
    created_at TEXT NOT NULL,
    ip         TEXT,
    form       TEXT NOT NULL,
    reason     TEXT NOT NULL,
    username   TEXT,
    user_agent TEXT
);
CREATE TABLE IF NOT EXISTS settings (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
"""

QUESTIONS = [
    "Santa packs {a} presents, then {b} more. How many presents is that?",
    "A tree has {a} red ornaments and {b} gold ones. How many ornaments in all?",
    "{a} elves are wrapping gifts and {b} more join them. How many elves now?",
    "You bake {a} gingerbread cookies, then {b} more. How many cookies?",
    "There are {a} stockings on the left and {b} on the right. How many stockings?",
]


# --------------------------------------------------------------------------
# Helpers
# --------------------------------------------------------------------------

def env_flag(name):
    return os.environ.get(name, "").strip().lower() in ("1", "true", "yes", "on")


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def connect_db():
    os.makedirs(DATA_DIR, exist_ok=True)
    con = sqlite3.connect(DB_PATH, timeout=10)
    con.row_factory = sqlite3.Row
    con.execute("PRAGMA foreign_keys = ON")
    return con


def init_db():
    con = connect_db()
    try:
        con.executescript(SCHEMA)
        con.execute("INSERT OR IGNORE INTO settings (key, value) VALUES ('registration_open', '1')")
        con.commit()
    finally:
        con.close()


def load_secret_key():
    key = os.environ.get("WISHLIST_SECRET_KEY")
    if key:
        return key
    os.makedirs(DATA_DIR, exist_ok=True)
    path = os.path.join(DATA_DIR, "secret_key")
    if not os.path.exists(path):
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(secrets.token_hex(32))
    with open(path, encoding="utf-8") as fh:
        return fh.read().strip()


class RateLimiter:
    """In-memory sliding-window counters (one server process)."""

    def __init__(self):
        self.lock = threading.Lock()
        self.events = defaultdict(deque)

    def _trim(self, key, window):
        queue = self.events[key]
        cutoff = time.time() - window
        while queue and queue[0] <= cutoff:
            queue.popleft()
        return queue

    def count(self, key, window):
        with self.lock:
            return len(self._trim(key, window))

    def record(self, key):
        with self.lock:
            self.events[key].append(time.time())

    def allow(self, key, limit, window):
        """Record an event and return True, or return False if over the limit."""
        with self.lock:
            queue = self._trim(key, window)
            if len(queue) >= limit:
                return False
            queue.append(time.time())
            return True


limiter = RateLimiter()
used_nonces = {}
used_nonces_lock = threading.Lock()


# --------------------------------------------------------------------------
# App setup
# --------------------------------------------------------------------------

init_db()

app = Flask(__name__)
app.config.update(
    SECRET_KEY=load_secret_key(),
    SESSION_COOKIE_NAME="wishlist_session",
    SESSION_COOKIE_HTTPONLY=True,
    SESSION_COOKIE_SAMESITE="Lax",
    SESSION_COOKIE_SECURE=env_flag("WISHLIST_SECURE_COOKIES"),
    PERMANENT_SESSION_LIFETIME=timedelta(days=30),
    MAX_CONTENT_LENGTH=64 * 1024,
)
if env_flag("WISHLIST_TRUST_PROXY"):
    app.wsgi_app = ProxyFix(app.wsgi_app, x_for=1, x_proto=1, x_host=1)

DUMMY_HASH = generate_password_hash(secrets.token_hex(16))


def get_db():
    if "db" not in g:
        g.db = connect_db()
    return g.db


@app.teardown_appcontext
def close_db(_exc):
    db = g.pop("db", None)
    if db is not None:
        db.close()


def client_ip():
    return request.remote_addr or "unknown"


def get_setting(key, default=""):
    row = get_db().execute("SELECT value FROM settings WHERE key = ?", (key,)).fetchone()
    return row["value"] if row else default


def set_setting(key, value):
    db = get_db()
    db.execute("INSERT INTO settings (key, value) VALUES (?, ?) "
               "ON CONFLICT(key) DO UPDATE SET value = excluded.value", (key, value))
    db.commit()


def registration_open():
    return get_setting("registration_open", "1") == "1"


def log_bot(form, reason, username=None):
    db = get_db()
    db.execute(
        "INSERT INTO bot_events (created_at, ip, form, reason, username, user_agent) "
        "VALUES (?, ?, ?, ?, ?, ?)",
        (now_iso(), client_ip(), form, reason, (username or "")[:60],
         (request.headers.get("User-Agent") or "")[:300]))
    db.execute("DELETE FROM bot_events WHERE id NOT IN "
               "(SELECT id FROM bot_events ORDER BY id DESC LIMIT 1000)")
    db.commit()
    app.logger.warning("Bot trap (%s) from %s: %s", form, client_ip(), reason)


# ---- CSRF -----------------------------------------------------------------

def csrf_token():
    if "csrf" not in session:
        session["csrf"] = secrets.token_urlsafe(32)
    return session["csrf"]


app.jinja_env.globals["csrf_token"] = csrf_token


@app.before_request
def load_user_and_check_csrf():
    g.user = None
    uid = session.get("uid")
    if uid is not None:
        g.user = get_db().execute("SELECT * FROM users WHERE id = ?", (uid,)).fetchone()
        if g.user is None:          # account was deleted
            session.pop("uid", None)
    if request.method == "POST":
        sent = request.form.get("csrf_token", "")
        expected = session.get("csrf", "")
        if not sent or not expected or not hmac.compare_digest(sent, expected):
            abort(400, "Your session expired. Please go back, reload the page and try again.")


@app.after_request
def security_headers(resp):
    resp.headers["Content-Security-Policy"] = (
        "default-src 'self'; img-src 'self' data:; style-src 'self'; script-src 'self'; "
        "form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
    resp.headers["X-Content-Type-Options"] = "nosniff"
    resp.headers["X-Frame-Options"] = "DENY"
    # no-referrer keeps the private share link from leaking to shop sites.
    resp.headers["Referrer-Policy"] = "no-referrer"
    return resp


# ---- Bot traps --------------------------------------------------------------

def _sign(payload):
    return hmac.new(app.secret_key.encode(), payload.encode(), hashlib.sha256).hexdigest()


def make_form_token(form_name):
    """Signed token holding the time the form was served and a sum question."""
    a = secrets.randbelow(8) + 2
    b = secrets.randbelow(8) + 2
    nonce = secrets.token_hex(8)
    payload = f"{form_name}|{int(time.time())}|{a}|{b}|{nonce}"
    question = QUESTIONS[int(nonce, 16) % len(QUESTIONS)].format(a=a, b=b)
    return {"token": f"{payload}|{_sign(payload)}", "nonce": nonce, "question": question}


def read_form_token(token, form_name):
    parts = token.split("|")
    if len(parts) != 6:
        return None
    payload = "|".join(parts[:5])
    if not hmac.compare_digest(parts[5], _sign(payload)):
        return None
    name, ts, a, b, nonce = parts[:5]
    if name != form_name:
        return None
    try:
        return {"ts": int(ts), "a": int(a), "b": int(b), "nonce": nonce}
    except ValueError:
        return None


def claim_nonce(nonce):
    """Each served form can be submitted once."""
    now = time.time()
    with used_nonces_lock:
        for key in [k for k, exp in used_nonces.items() if exp < now]:
            del used_nonces[key]
        if nonce in used_nonces:
            return False
        used_nonces[nonce] = now + MAX_FORM_SECONDS + 60
        return True


def check_bot_traps(form_name):
    """Return None if the request passes, 'expired', or a bot reason string."""
    if request.form.get("website", "").strip():
        return "honeypot field was filled in"
    info = read_form_token(request.form.get("form_token", ""), form_name)
    if info is None:
        return "form token missing or tampered with"
    if not claim_nonce(info["nonce"]):
        return "same form submitted more than once"
    elapsed = time.time() - info["ts"]
    if elapsed < MIN_FORM_SECONDS:
        return f"submitted too fast ({elapsed:.1f} seconds)"
    if elapsed > MAX_FORM_SECONDS:
        return "expired"
    if request.form.get("js_check", "") != info["nonce"][::-1]:
        return "JavaScript check failed"
    g.form_info = info
    return None


# ---- Auth helpers -----------------------------------------------------------

def login_user(user):
    session.clear()
    session.permanent = True
    session["uid"] = user["id"]
    db = get_db()
    db.execute("UPDATE users SET last_login_at = ? WHERE id = ?", (now_iso(), user["id"]))
    db.commit()


def login_required(view):
    @wraps(view)
    def wrapped(*args, **kwargs):
        if g.user is None:
            flash("Please log in first.", "info")
            return redirect(url_for("login"))
        return view(*args, **kwargs)
    return wrapped


def admin_required(view):
    @wraps(view)
    def wrapped(*args, **kwargs):
        if g.user is None:
            return redirect(url_for("login"))
        if not g.user["is_admin"]:
            abort(404)
        return view(*args, **kwargs)
    return wrapped


def new_share_token():
    return secrets.token_urlsafe(9)


def normalize_url(raw):
    url = (raw or "").strip()
    if not url:
        return None, "Please paste a link."
    if len(url) > 2048:
        return None, "That link is too long."
    if not re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*://", url):
        url = "https://" + url
    parsed = urlparse(url)
    bad = "That doesn't look like a web link. It should start with https://"
    if parsed.scheme.lower() not in ("http", "https") or " " in url:
        return None, bad
    try:
        parsed.port                     # raises ValueError for "javascript:alert(1)"
    except ValueError:
        return None, bad
    if not parsed.hostname or "." not in parsed.hostname:
        return None, bad
    return url, None


# ---- Template filters ---------------------------------------------------------

@app.template_filter("nicedate")
def nicedate(value, with_time=False):
    if not value:
        return "-"
    dt = datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ")
    text = f"{dt:%b} {dt.day}, {dt.year}"
    if with_time:
        text += f" {dt:%H:%M} UTC"
    return text


@app.template_filter("host")
def host_filter(url):
    host = urlparse(url).hostname or url
    return host[4:] if host.startswith("www.") else host


# --------------------------------------------------------------------------
# Public pages
# --------------------------------------------------------------------------

@app.route("/")
def index():
    return render_template("index.html")


@app.route("/register", methods=["GET", "POST"])
def register():
    if g.user:
        return redirect(url_for("dashboard"))
    is_open = registration_open()
    form = {"username": "", "display_name": ""}

    if request.method == "POST" and is_open:
        ip = client_ip()
        if not limiter.allow(f"register-attempt:{ip}", 20, 3600):
            return render_template("error.html", code=429, title="Slow down, reindeer",
                                   message="Too many sign-up attempts. Please wait an hour."), 429

        problem = check_bot_traps("register")
        if problem == "expired":
            flash("That form was open too long. Please fill it in again.", "error")
        elif problem:
            log_bot("register", problem, request.form.get("username"))
            flash("Sorry, we couldn't create that account. Please try again.", "error")
        else:
            form["username"] = request.form.get("username", "").strip()
            form["display_name"] = request.form.get("display_name", "").strip()
            password = request.form.get("password", "")
            errors = []
            info = g.form_info
            if request.form.get("answer", "").strip() != str(info["a"] + info["b"]):
                errors.append("The answer to the Christmas question wasn't right.")
            if not USERNAME_RE.match(form["username"]):
                errors.append("Username must be 3-30 characters: letters, numbers, . _ or -")
            if not 1 <= len(form["display_name"]) <= 40:
                errors.append("Please enter your name (up to 40 characters).")
            if not 8 <= len(password) <= 128:
                errors.append("Password must be at least 8 characters.")
            if password != request.form.get("confirm", ""):
                errors.append("The two passwords don't match.")
            db = get_db()
            if not errors and db.execute("SELECT 1 FROM users WHERE username = ?",
                                         (form["username"],)).fetchone():
                errors.append("That username is taken. Please pick another.")
            if not errors and not limiter.allow(f"register-ok:{ip}", 5, 86400):
                log_bot("register", "more than 5 accounts from one address in a day",
                        form["username"])
                errors.append("Sorry, we couldn't create that account. Please try again later.")
            if errors:
                for err in errors:
                    flash(err, "error")
            else:
                try:
                    db.execute(
                        "INSERT INTO users (username, display_name, password_hash, share_token, "
                        "created_at, created_ip) VALUES (?, ?, ?, ?, ?, ?)",
                        (form["username"], form["display_name"], generate_password_hash(password),
                         new_share_token(), now_iso(), ip))
                    db.commit()
                except sqlite3.IntegrityError:
                    flash("That username is taken. Please pick another.", "error")
                else:
                    user = db.execute("SELECT * FROM users WHERE username = ?",
                                      (form["username"],)).fetchone()
                    login_user(user)
                    flash("Welcome! Your wish list is ready. Paste your first link below.", "success")
                    return redirect(url_for("dashboard"))

    return render_template("register.html", is_open=is_open, form=form,
                           ft=make_form_token("register"))


@app.route("/login", methods=["GET", "POST"])
def login():
    if g.user:
        return redirect(url_for("dashboard"))
    username = ""
    if request.method == "POST":
        ip = client_ip()
        username = request.form.get("username", "").strip()
        if request.form.get("website", "").strip():
            log_bot("login", "honeypot field was filled in", username)
            flash("Wrong username or password.", "error")
            return render_template("login.html", username=username)
        ip_key, user_key = f"login-fail:{ip}", f"login-fail-user:{username.lower()}"
        if limiter.count(ip_key, 900) >= 10 or limiter.count(user_key, 900) >= 10:
            return render_template("error.html", code=429, title="Slow down, reindeer",
                                   message="Too many failed logins. Please wait 15 minutes."), 429
        user = get_db().execute("SELECT * FROM users WHERE username = ?", (username,)).fetchone()
        if user and check_password_hash(user["password_hash"], request.form.get("password", "")):
            login_user(user)
            return redirect(url_for("dashboard"))
        if user is None:
            check_password_hash(DUMMY_HASH, "x")   # same timing as a real check
        limiter.record(ip_key)
        limiter.record(user_key)
        flash("Wrong username or password.", "error")
    return render_template("login.html", username=username)


@app.route("/logout", methods=["POST"])
def logout():
    session.clear()
    flash("You're logged out. Merry Christmas!", "success")
    return redirect(url_for("index"))


@app.route("/list/<token>")
def view_list(token):
    owner = get_db().execute("SELECT * FROM users WHERE share_token = ?", (token,)).fetchone()
    if owner is None:
        abort(404)
    items = get_db().execute("SELECT * FROM items WHERE user_id = ? ORDER BY id DESC",
                             (owner["id"],)).fetchall()
    is_owner = g.user is not None and g.user["id"] == owner["id"]
    return render_template("list.html", owner=owner, items=items, is_owner=is_owner)


# --------------------------------------------------------------------------
# Signed-in pages
# --------------------------------------------------------------------------

@app.route("/my-list")
@login_required
def dashboard():
    items = get_db().execute("SELECT * FROM items WHERE user_id = ? ORDER BY id DESC",
                             (g.user["id"],)).fetchall()
    share_url = url_for("view_list", token=g.user["share_token"], _external=True)
    return render_template("dashboard.html", items=items, share_url=share_url,
                           max_items=MAX_ITEMS_PER_USER)


@app.route("/items", methods=["POST"])
@login_required
def add_item():
    db = get_db()
    count = db.execute("SELECT COUNT(*) FROM items WHERE user_id = ?", (g.user["id"],)).fetchone()[0]
    if count >= MAX_ITEMS_PER_USER:
        flash(f"Your list is full ({MAX_ITEMS_PER_USER} items). Remove one to add another.", "error")
        return redirect(url_for("dashboard"))
    url, error = normalize_url(request.form.get("url"))
    title = request.form.get("title", "").strip()[:120]
    note = request.form.get("note", "").strip()[:300]
    if error:
        flash(error, "error")
        return redirect(url_for("dashboard"))
    db.execute("INSERT INTO items (user_id, url, title, note, created_at) VALUES (?, ?, ?, ?, ?)",
               (g.user["id"], url, title or None, note or None, now_iso()))
    db.commit()
    flash("Added to your list.", "success")
    return redirect(url_for("dashboard"))


@app.route("/items/<int:item_id>/delete", methods=["POST"])
@login_required
def delete_item(item_id):
    db = get_db()
    db.execute("DELETE FROM items WHERE id = ? AND user_id = ?", (item_id, g.user["id"]))
    db.commit()
    flash("Removed from your list.", "success")
    return redirect(url_for("dashboard"))


@app.route("/share/new", methods=["POST"])
@login_required
def regenerate_share():
    db = get_db()
    db.execute("UPDATE users SET share_token = ? WHERE id = ?", (new_share_token(), g.user["id"]))
    db.commit()
    flash("You have a new share link. The old link no longer works.", "success")
    return redirect(url_for("dashboard"))


@app.route("/account/name", methods=["POST"])
@login_required
def change_name():
    name = request.form.get("display_name", "").strip()
    if not 1 <= len(name) <= 40:
        flash("Please enter your name (up to 40 characters).", "error")
    else:
        db = get_db()
        db.execute("UPDATE users SET display_name = ? WHERE id = ?", (name, g.user["id"]))
        db.commit()
        flash("Name updated.", "success")
    return redirect(url_for("dashboard"))


@app.route("/account/delete", methods=["POST"])
@login_required
def delete_account():
    if g.user["is_admin"]:
        flash("Admin accounts can't be deleted from here.", "error")
        return redirect(url_for("dashboard"))
    if not check_password_hash(g.user["password_hash"], request.form.get("password", "")):
        flash("That password isn't right, so your account was not deleted.", "error")
        return redirect(url_for("dashboard"))
    db = get_db()
    db.execute("DELETE FROM users WHERE id = ?", (g.user["id"],))
    db.commit()
    session.clear()
    flash("Your account and wish list were deleted.", "success")
    return redirect(url_for("index"))


# --------------------------------------------------------------------------
# Admin portal
# --------------------------------------------------------------------------

@app.route("/admin")
@admin_required
def admin():
    db = get_db()
    users = db.execute(
        "SELECT u.*, (SELECT COUNT(*) FROM items i WHERE i.user_id = u.id) AS item_count "
        "FROM users u ORDER BY u.id DESC").fetchall()
    events = db.execute("SELECT * FROM bot_events ORDER BY id DESC LIMIT 200").fetchall()
    week_ago = (datetime.now(timezone.utc) - timedelta(days=7)).strftime("%Y-%m-%dT%H:%M:%SZ")
    stats = {
        "users": len(users),
        "wishes": db.execute("SELECT COUNT(*) FROM items").fetchone()[0],
        "bots_week": db.execute("SELECT COUNT(*) FROM bot_events WHERE created_at >= ?",
                                (week_ago,)).fetchone()[0],
    }
    return render_template("admin.html", users=users, events=events, stats=stats,
                           is_open=registration_open())


@app.route("/admin/users/<int:user_id>/delete", methods=["POST"])
@admin_required
def admin_delete_user(user_id):
    db = get_db()
    target = db.execute("SELECT * FROM users WHERE id = ?", (user_id,)).fetchone()
    if target is None:
        flash("That user no longer exists.", "error")
    elif target["is_admin"]:
        flash("Admin accounts can't be deleted from the portal.", "error")
    else:
        count = db.execute("SELECT COUNT(*) FROM items WHERE user_id = ?", (user_id,)).fetchone()[0]
        db.execute("DELETE FROM users WHERE id = ?", (user_id,))
        db.commit()
        flash(f"Deleted {target['username']} and their {count} list item(s).", "success")
    return redirect(url_for("admin"))


@app.route("/admin/registration", methods=["POST"])
@admin_required
def admin_registration():
    is_open = request.form.get("open") == "1"
    set_setting("registration_open", "1" if is_open else "0")
    flash("Sign-ups are now open." if is_open else "Sign-ups are now closed.", "success")
    return redirect(url_for("admin"))


@app.route("/admin/bot-log/clear", methods=["POST"])
@admin_required
def admin_clear_bot_log():
    db = get_db()
    db.execute("DELETE FROM bot_events")
    db.commit()
    flash("Bot trap log cleared.", "success")
    return redirect(url_for("admin"))


# --------------------------------------------------------------------------
# Errors
# --------------------------------------------------------------------------

@app.errorhandler(400)
def bad_request(err):
    return render_template("error.html", code=400, title="Something went wrong",
                           message=err.description), 400


@app.errorhandler(404)
def not_found(_err):
    return render_template("error.html", code=404, title="Lost in the snow",
                           message="We couldn't find that page. If someone sent you a list "
                                   "link, ask them for a fresh one."), 404


@app.errorhandler(413)
def too_large(_err):
    return render_template("error.html", code=413, title="Too much",
                           message="That was more than we can take in one go."), 413


@app.errorhandler(500)
def server_error(_err):
    return render_template("error.html", code=500, title="The elves dropped something",
                           message="Something broke on our side. Please try again."), 500


# --------------------------------------------------------------------------
# Command line
# --------------------------------------------------------------------------

def read_new_password():
    if not sys.stdin.isatty():          # allows: "pw" | python app.py create-admin name
        password = sys.stdin.readline().rstrip("\r\n")
    else:
        password = getpass.getpass("Password (8+ characters): ")
        if password != getpass.getpass("Password again: "):
            sys.exit("The passwords don't match.")
    if not 8 <= len(password) <= 128:
        sys.exit("Password must be 8-128 characters.")
    return password


def cmd_create_admin(username):
    con = connect_db()
    try:
        user = con.execute("SELECT * FROM users WHERE username = ?", (username,)).fetchone()
        if user:
            con.execute("UPDATE users SET is_admin = 1 WHERE id = ?", (user["id"],))
            con.commit()
            print(f"{user['username']} is now an admin (password unchanged).")
            return
        if not USERNAME_RE.match(username):
            sys.exit("Username must be 3-30 characters: letters, numbers, . _ or -")
        password = read_new_password()
        con.execute(
            "INSERT INTO users (username, display_name, password_hash, share_token, is_admin, "
            "created_at, created_ip) VALUES (?, ?, ?, ?, 1, ?, 'command line')",
            (username, username, generate_password_hash(password), new_share_token(), now_iso()))
        con.commit()
        print(f"Admin account {username} created. Log in and open /admin.")
    finally:
        con.close()


def cmd_reset_password(username):
    con = connect_db()
    try:
        user = con.execute("SELECT * FROM users WHERE username = ?", (username,)).fetchone()
        if user is None:
            sys.exit(f"No user named {username}.")
        password = read_new_password()
        con.execute("UPDATE users SET password_hash = ? WHERE id = ?",
                    (generate_password_hash(password), user["id"]))
        con.commit()
        print(f"Password for {user['username']} was changed.")
    finally:
        con.close()


def main():
    parser = argparse.ArgumentParser(description="Christmas Wish List")
    sub = parser.add_subparsers(dest="command")
    serve = sub.add_parser("serve", help="run the web server (default)")
    serve.add_argument("--host", default=os.environ.get("WISHLIST_HOST", "127.0.0.1"))
    serve.add_argument("--port", type=int, default=int(os.environ.get("WISHLIST_PORT", "8080")))
    serve.add_argument("--dev", action="store_true", help="Flask debug server with auto-reload")
    sub.add_parser("create-admin", help="create an admin, or promote a user").add_argument("username")
    sub.add_parser("reset-password", help="set a user's password").add_argument("username")
    args = parser.parse_args(sys.argv[1:] or ["serve"])

    if args.command == "create-admin":
        cmd_create_admin(args.username)
    elif args.command == "reset-password":
        cmd_reset_password(args.username)
    else:
        con = connect_db()
        admins = con.execute("SELECT COUNT(*) FROM users WHERE is_admin = 1").fetchone()[0]
        con.close()
        if not admins:
            print("No admin yet. Create one with: python app.py create-admin <username>")
        print(f"Wish list running at http://{args.host}:{args.port}/  (data: {DATA_DIR})")
        if args.dev:
            app.run(host=args.host, port=args.port, debug=True)
        else:
            from waitress import serve as waitress_serve
            waitress_serve(app, host=args.host, port=args.port, threads=8)


if __name__ == "__main__":
    main()
