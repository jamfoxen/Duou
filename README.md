<p align="center">
  <img src="docs/header.png" alt="Duou: notices things, so you don't have to.">
</p>

<h3 align="center">A personal assistant that gets real things done.</h3>

<p align="center">
  On your phone and your PC, on a server you run yourself.<br>
  <i>Duou</i>, said <code>ˈdjuːəʊ uː</code>
</p>

<p align="center">
  <a href="https://jamfoxen.github.io/Duou/">Website</a> ·
  <a href="#highlights">Highlights</a> ·
  <a href="#get-started">Get started</a> ·
  <a href="#privacy-and-security">Privacy</a> ·
  <a href="#roadmap">Roadmap</a>
</p>

---

Most assistants talk. Duou does the task: it runs commands, drives a browser, reads your email, works your PC, and
answers with just what you need, like a timeline, a table, a reminder or a button for the next step. It asks before
anything you can't take back.

## Highlights

### 🛠 It does the work
- **Its own Linux sandbox** with internet access, Python, Node and a real browser for sites with logins and checkouts.
  Each account gets a home folder that persists between chats.
- **Answers you can act on:** a headline, then cards for steps, places, tables, numbers, reminders, sources and
  one-tap follow-ups. Tap a source to open it.
- **Know-how:** it keeps notes on how it got things done, like a site's login or an API's quirks, so the second time is quick.

### 🖥 It works your PC
- **Computer use:** it sees your screen and clicks and types for you (KDE on Linux), with a clear sign while it works
  and Stop or Esc to end it. Start a message with `/computer` to make sure it does.
- **Opens things directly:** "open TAMO in Firefox" just happens, no screen control needed.
- **Your PC instead of the cloud:** switch a thread to *Your PC* and its commands run on your own computer, on your own files.
- **A real desktop app:** it starts when you log in, waits in the tray, and opens with a splash.

### 📱 It knows your day
- **A Home screen that thinks:** instead of a list of chats, a few sentences about what actually needs you, each
  with a button for the next step.
- **Email:** connect Gmail, iCloud, Yahoo or any IMAP account. It tells you only about mail that needs you, and
  searches, drafts and, with your OK, sends.
- **News and watchers:** "keep me posted on new AI models" or "tell me when the PS5 drops under €400". It watches,
  checks it's really what you asked for, then notifies you.
- **Your phone:** on Android it opens apps, sets alarms and timers, and texts your contacts.
- **Memory:** facts about you it keeps for good, recent topics to pick up where you left off, all visible and deletable.
  Start a message with `/temp` and it remembers nothing of that chat.

### 🔒 It asks first
- **Your rules:** sending, paying, booking, posting, deleting and using your computer each follow a rule in Settings:
  just do it, ask first, or never. You approve from the chat, Home or a notification.
- **Secrets stay secret:** saved cards, passwords and addresses are encrypted, and no model ever sees them.
  A password is only typed on the website it was saved for, by the server itself.

## Pick your model

Each account picks what runs its chats in **Settings → Brain**, and separately what drives the computer.

| | What it uses | Good to know |
|---|---|---|
| **Claude API** (default) | The Anthropic API, with the server's key | Sonnet for most chats, Opus for the really hard ones |
| **My Claude** | The owner's own Claude subscription, through Claude Code | Owner only. Pro at least; Max if you use Duou a lot |
| **GPT** | The OpenAI API | Optional |

## Get started

### Prerequisites

- **Server:** [Docker](https://docs.docker.com/engine/install/) and an [Anthropic API key](https://console.anthropic.com/).
- **Building the apps:** the [Flutter SDK](https://docs.flutter.dev/get-started/install). For the PC app, also
  Flutter's Linux build tools: `sudo apt install clang cmake ninja-build pkg-config libgtk-3-dev libgstreamer1.0-dev
  libgstreamer-plugins-base1.0-dev libsecret-1-dev` on Debian, Ubuntu or Mint, `sudo dnf install clang cmake ninja-build
  gtk3-devel gstreamer1-devel gstreamer1-plugins-base-devel libsecret-devel` on Fedora. For the phone app, the Android SDK
  (`flutter doctor` says what's missing).
- **Computer use on an X11 desktop** (Cinnamon, MATE, Xfce: no remote desktop portal there): `sudo apt install xdotool`.
  KDE and GNOME need nothing extra.
- **Location on a Linux PC:** GeoClue older than 2.7.2 (Mint 22, Ubuntu 24.04) still looks Wi-Fi up with Mozilla's
  shut-down service, so Duou never learns where the PC is. Point it at BeaconDB:
  ```sh
  sudo sed -i 's|^#url=https://location.services.mozilla.com.*|url=https://api.beacondb.net/v1/geolocate|' /etc/geoclue/geoclue.conf
  sudo systemctl restart geoclue
  ```

### 1. Run the server, once

You need Docker and an [Anthropic API key](https://console.anthropic.com/).

```sh
git clone https://github.com/jamfoxen/Duou.git duou && cd duou/server
cp .env.example .env              # your API key, a database password, your email
docker compose up -d --build      # the server, Postgres and the sandbox
```

To use Duou away from home, put the server behind a
[Cloudflare Tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/) pointing at `localhost:8787`.

### 2. Publish the apps

With the [Flutter SDK](https://docs.flutter.dev/get-started/install) installed:

```sh
DUOU_API=https://duou.yourdomain.com \
DUOU_RELEASE_TO=you@server:duou/server/downloads \
app/build.sh release              # builds the PC and phone apps and puts them on the server
```

### 3. Install them, anywhere

```sh
curl -fsSL https://duou.yourdomain.com/install.sh | bash
```

On a Linux PC, this installs the desktop app with its app menu entry, or updates it. For the phone, it installs over
USB if one is plugged in, and otherwise shows a QR code to scan. Run it again any time to update.

Open Duou and create your account with the email you put in `DUOU_OWNER_EMAIL`.

<details>
<summary><b>More setup:</b> My Claude, notifications, forgotten passwords</summary>

- **My Claude:** log in from Settings → Brain → My Claude login: sign in to Claude in any browser and paste back the code.
- **Notifications:** free, through Firebase Cloud Messaging. See [server/README.md](server/README.md#notifications-free-firebase-cloud-messaging).
- **Forgot your password:** `docker compose exec server bin/set-password you@example.com` sets a new one.
- **Just one app:** `app/build.sh pc` or `app/build.sh apk` builds it locally without publishing.

</details>

<details>
<summary><b>Configuration:</b> everything in <code>server/.env</code></summary>

| Variable | Required | What it does |
|---|---|---|
| `ANTHROPIC_API_KEY` | yes | Claude for chats and background jobs |
| `POSTGRES_PASSWORD` | yes | The database password (also inside `DATABASE_URL`) |
| `DUOU_OWNER_EMAIL` | yes | Your account: the only one that can use My Claude and Settings → Advanced |
| `DUOU_SECRET_KEY` | yes | Encrypts saved cards and passwords. Make one with `openssl rand -base64 32`; lose it and they can't be read |
| `DUOU_ALLOWED_EMAILS` | no | Others who may sign up, comma-separated. Empty means just you |
| `OPENAI_API_KEY`, `OPENAI_MODEL` | no | Turns on GPT |
| `OPENAI_SMALL_MODEL` | no | A cheaper GPT model for the background jobs |
| `OPENAI_PRICES` | no | GPT prices for the spending cap, as `input,output,cached` US cents per million tokens |
| `DUOU_SESSION_BUDGET_CENTS` | no | Spending cap per chat, default 200 (2 USD) |
| `TZ` | no | Time zone for the times the server shows, like `Europe/Vilnius` |

The small background jobs (choosing a model, the Home brief, news, sorting email) can each run on the Claude API,
GPT or My Claude, chosen by the owner in Settings → Advanced.

</details>

## Privacy and security

- **Your server, your data.** Chats, memory and accounts live in your own Postgres. Nothing leaves it except the model calls.
- **No model sees your secrets or location.** It writes placeholders like `&location&` or `&billing.visa.number&`;
  the server fills them in only where they're used and scrubs them out of everything the model reads.
- **Passwords only go where they belong.** Duou logs in through the server's own browser, which checks the page is
  on the saved website before typing. The model only ever gets the logged-in cookies.
- **Payments are checked by the server**, against your rule and spending limit, so the model can't pay around them.
- **The sandbox is walled off:** its own network, no host folders, capped at 2 CPUs, 2 GB and 512 processes.
- **Accounts:** sign-up by email allowlist, scrypt-hashed passwords, and a lockout after five wrong tries.
- **Leave any time:** export everything or delete your account in Settings.

> The server container gets the host's Docker socket to run commands in the sandbox, which makes it as powerful as
> root on that machine. The sandbox itself gets no such access.

## How it works

```
 Phone and PC apps ──HTTPS / SSE──▶ Duou server ──▶ Claude (API or Claude Code) or GPT
 (Flutter)    ▲                        │   ▲
              └── link: PC commands,   │   └── tool calls: bash, browser, email, phone, PC, memory
                  screen and clicks    ├──▶ sandbox container: one Linux user per account
                                       └──▶ Postgres: accounts, chats, memory, reminders, news
```

The server runs its own tool loop: the model asks for a tool, the server runs it (in the sandbox, on your phone or
PC, or in the database) and sends back the result until the answer is ready. Close the app mid-task and it keeps
going; you get a notification when it's done.

<details>
<summary><b>Development</b> and project layout</summary>

```sh
cd server && npm install && npm run check && npm test
cd app && flutter analyze && flutter test
./dev.sh              # flutter run on a phone, hot reload on every save
./dev.sh apk debug    # for phones that block USB installs: install by hand, then ./dev.sh attach
```

```
app/          Flutter app: phone (lib/main.dart) and PC (lib/desktop.dart)
  build.sh      build the PC app or the APK, or release both for install.sh
  dev.sh        run, hot reload, or build an APK onto a plugged-in phone
server/       Node.js + TypeScript, no framework
  src/          tool loop (chat.ts), tools and prompt (agent.ts), brains (cli.ts, openai.ts),
                PC link (link.ts), logins (login.ts), placeholders (vault.ts), news, Home brief
  bin/          install.sh, and admin commands
  sandbox/      the sandbox image
docs/         images for this README
```

More about running and tuning the server: [server/README.md](server/README.md).

</details>

## Roadmap

- [x] A browser for the agent, for sites with logins and checkouts
- [x] Watchers and scheduled tasks
- [x] Temporary chats with `/temp`
- [x] A personality, with humour and your own notes
- [x] A PC app on the same account, with threads that run their commands on your PC
- [x] Computer use on KDE, with its own permission and model choice
- [x] One-line install and update for the PC and phone apps
- [ ] iOS: built and tested on an iPhone, with phone actions as far as iOS allows
- [ ] Self-hosted models (Ollama, vLLM and other OpenAI-compatible servers)
- [ ] Duous talking to each other: "when is Ana free to go shopping?" and your Duou asks Ana's, sharing only what
  the question needs, with each person choosing whose Duous may reach theirs
- [x] Waiting on your PC: "when this download finishes, move it to Projects and run the tests"

## Status

Early, and built for one person and a few friends. Expect rough edges.

## License

[PolyForm Noncommercial 1.0.0](LICENSE.md): use it, run it, change it and share it for any noncommercial purpose.
Copies and changed versions keep the `Required Notice:` line naming the author. Want to use it commercially? Open an
issue and ask.
