# Christmas Wish List

A small website where people create an account, paste links to gifts they
want, and share one personal link so family and friends can view the list.
Includes bot traps on sign-up and an admin portal for deleting accounts.

Built with Python, Flask and SQLite. Version 1.0.

## Features

- Sign up, log in, log out. Passwords are stored as scrypt hashes.
- Add a wish: a link (required), a name and a note (optional). Remove wishes.
  Links without `https://` get it added; anything that isn't an http/https
  web link is rejected. Up to 100 wishes per person.
- Personal share link (`/list/<random code>`). Anyone with the link can view
  the list; only the owner can change it. "Make a new link" replaces the code
  and the old link stops working.
- Account settings: change the name shown on the list, delete the account.
- Light and dark theme follow the visitor's device setting. Works on phones.

## Bot traps (sign-up form)

| Trap | What it catches |
|---|---|
| Honeypot field | A hidden "website" field people never see. Bots that fill every field get caught. Also on the login form. |
| Time check | The form must be open at least 3 seconds before it is submitted. |
| JavaScript check | The browser must run a small script that fills a hidden field. |
| One-use form | Each sign-up form can be submitted once; replays are rejected. |
| Christmas question | A simple sum, such as "Santa packs 4 presents, then 3 more". |
| Rate limits | 20 sign-up attempts per address per hour; 5 new accounts per address per day; 10 failed logins per address or username per 15 minutes. |

A trapped bot sees a generic "couldn't create that account" message. Each
catch is written to the bot trap log in the admin portal. A wrong answer to
the Christmas question is treated as a human mistake and is not logged.

## Admin portal (`/admin`)

- Counts of accounts, wishes and bots blocked in the last 7 days.
- Account list with wish count, join date, last login and sign-up address.
  Filter box. **Delete** removes the account and all of its wishes. Admin
  accounts cannot be deleted from the portal.
- Open or close sign-ups. When closed, nobody can create an account; existing
  users can still log in.
- Bot trap log (latest 200 shown, 1000 kept), with a Clear button.

Non-admins who open `/admin` get a "page not found" page.

## Setup (Windows, PowerShell)

Requires Python 3.10 or later.

```powershell
cd "Christmas Wishlist"
python -m venv .venv
.\.venv\Scripts\python.exe -m pip install -r requirements.txt
```

Create your admin account (asks for a password twice):

```powershell
.\.venv\Scripts\python.exe app.py create-admin <username>
```

Start the site:

```powershell
.\.venv\Scripts\python.exe app.py serve
```

Open http://127.0.0.1:8080, log in, and select **Admin** in the header.

Other commands:

| Command | What it does |
|---|---|
| `app.py serve --host 0.0.0.0 --port 8080` | Listen on all network adapters (needed for other devices) |
| `app.py serve --dev` | Flask debug server; reloads when files change |
| `app.py create-admin <username>` | Creates an admin, or makes an existing user an admin |
| `app.py reset-password <username>` | Sets a new password for any user |

The production server (waitress) loads templates once. Restart it after
changing files.

## Data

Everything is stored in the `instance` folder next to `app.py`:

- `wishlist.db` - the SQLite database (accounts, wishes, bot log, settings)
- `secret_key` - signs login cookies and form tokens. If it changes, everyone
  is logged out.

`instance` is in `.gitignore`. Back it up to keep your data. Because this
folder may be inside OneDrive, you can move the data elsewhere with the
`WISHLIST_DATA_DIR` environment variable.

## Putting it on the internet

The site has no HTTPS of its own. Put it behind something that provides
HTTPS, for example Caddy, nginx, IIS with URL Rewrite, or a Cloudflare
Tunnel. Then set:

| Environment variable | Value | Why |
|---|---|---|
| `WISHLIST_TRUST_PROXY` | `1` | Use the visitor's real address and `https` in share links. Set only when behind a proxy. |
| `WISHLIST_SECURE_COOKIES` | `1` | Login cookie is sent only over HTTPS. |
| `WISHLIST_SECRET_KEY` | long random text | Optional; replaces the `instance\secret_key` file. |
| `WISHLIST_HOST`, `WISHLIST_PORT` | for example `127.0.0.1`, `8080` | Defaults for `serve`. |

Rate limits are kept in memory, so they reset when the server restarts.

## Security notes

- Every form has a CSRF token. Session cookies are HttpOnly and SameSite=Lax.
- Content-Security-Policy allows only the site's own scripts and styles.
- `Referrer-Policy: no-referrer` stops shop sites from seeing a visitor's
  share link when they click a gift.
- Share pages carry `noindex` so search engines don't list them.
