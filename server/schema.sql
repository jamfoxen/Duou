-- Duou schema. The server runs this at startup; every statement is safe to repeat.

create table if not exists users (
  id uuid primary key default gen_random_uuid(),
  email text not null unique,         -- stored lowercase
  password_hash text not null,        -- scrypt, see auth.ts
  settings jsonb not null default '{}',
  tz_offset_min int,                  -- from the phone's last message, for quiet hours and the morning brief
  last_seen timestamptz,              -- last time Home opened, for "done while you were away"
  last_brief date,
  created_at timestamptz not null default now()
);

-- Sign-in tokens. Only a SHA-256 of each token is kept, so a database leak doesn't hand out logins.
create table if not exists sessions (
  token_hash text primary key,
  user_id uuid not null references users on delete cascade,
  created_at timestamptz not null default now(),
  last_used timestamptz not null default now()
);

-- Duou's own know-how: how it got things done (a site's login flow, an API's quirks), kept per account
-- and apart from what it knows about the person, so the next run follows the method instead of rediscovering it.
create table if not exists know_how (
  user_id uuid not null references users on delete cascade,
  topic text not null,
  how text not null,
  updated_at timestamptz not null default now(),
  primary key (user_id, topic)
);

-- The user's secrets, apart by kind (billing: cards; passwords: logins; addresses: places like home; keys: API keys and tokens). data is the entry's
-- fields as JSON, sealed with AES-256-GCM under DUOU_SECRET_KEY (secrets.ts). Models see only placeholders.
create table if not exists secrets (
  user_id uuid not null references users on delete cascade,
  kind text not null check (kind in ('billing', 'passwords', 'addresses', 'keys')),
  label text not null,
  data text not null,
  updated_at timestamptz not null default now(),
  primary key (user_id, kind, label)
);
-- Tables made before addresses existed keep the old check.
alter table secrets drop constraint if exists secrets_kind_check;
alter table secrets add constraint secrets_kind_check check (kind in ('billing', 'passwords', 'addresses', 'keys'));

-- Email accounts over IMAP/SMTP. password is an app password, sealed like secrets. last_uid is how far the
-- watcher has read the inbox; uid_validity changes when the server renumbers it.
create table if not exists mail_accounts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references users on delete cascade,
  label text not null,
  address text not null,
  imap_host text not null,
  smtp_host text not null,
  smtp_port int not null,
  password text not null,
  last_uid bigint,
  uid_validity text,
  checked_at timestamptz,
  last_error text,
  created_at timestamptz not null default now(),
  unique (user_id, label)
);

-- New mail the watcher found important, for the Home brief.
create table if not exists mail_alerts (
  account_id uuid not null references mail_accounts on delete cascade,
  user_id uuid not null references users on delete cascade,
  uid bigint not null,
  sender text not null,
  subject text not null,
  why text not null,
  at timestamptz not null default now(),
  primary key (account_id, uid)
);

-- Every model call's estimated cost, for Settings → AI spend. user_id is null for jobs shared by everyone (news).
create table if not exists spend (
  id bigserial primary key,
  user_id uuid references users on delete cascade,
  brain text not null, -- claude_api, claude_subscription or openai
  job text not null, -- chat, routing, brief or news
  cents real not null,
  at timestamptz not null default now()
);
create index if not exists spend_at on spend (at);

create table if not exists facts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references users on delete cascade,
  text text not null,
  created_at timestamptz not null default now(),
  unique (user_id, text)
);

-- One row per Managed Agents session.
create table if not exists chats (
  id text primary key,
  user_id uuid not null references users on delete cascade,
  "where" text not null,
  model text not null,
  title text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists chats_user on chats (user_id, updated_at desc);

create table if not exists turns (
  id bigint generated always as identity primary key,
  chat_id text not null references chats on delete cascade,
  user_id uuid not null references users on delete cascade,
  prompt text not null,
  answer jsonb,
  steps jsonb not null default '[]',
  created_at timestamptz not null default now()
);
create index if not exists turns_chat on turns (chat_id, id);
create index if not exists turns_user on turns (user_id, created_at desc);

-- Mid-term memory: one topic per chat.
create table if not exists threads (
  chat_id text primary key references chats on delete cascade,
  user_id uuid not null references users on delete cascade,
  title text not null,
  summary text not null,
  loose_end text,
  kept boolean not null default false,
  updated_at timestamptz not null default now()
);
create index if not exists threads_user on threads (user_id, updated_at desc);

create table if not exists reminders (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references users on delete cascade,
  chat_id text references chats on delete set null,
  at timestamptz not null,
  title text not null,
  sent boolean not null default false
);
create index if not exists reminders_due on reminders (at) where not sent;

create table if not exists devices (
  token text primary key,
  user_id uuid not null references users on delete cascade,
  created_at timestamptz not null default now()
);

-- Claude logins went through a borrowed client id; the owner's subscription now runs through Claude Code instead.
drop table if exists oauth_tokens;

-- News: items are shared, interests and matches are per person. Embeddings are 384 floats (all-MiniLM).
create table if not exists news_items (
  id text primary key,
  feed text not null,
  title text not null,
  link text not null,
  summary text not null default '',
  source text not null,
  published text,
  embedding real[] not null,
  created_at timestamptz not null default now()
);
create index if not exists news_items_feed on news_items (feed);
create index if not exists news_items_new on news_items (created_at desc);

create table if not exists feeds (
  user_id uuid not null references users on delete cascade,
  url text not null,
  primary key (user_id, url)
);

create table if not exists interests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references users on delete cascade,
  topic text not null,
  embedding real[] not null,
  created_at timestamptz not null default now()
);
create unique index if not exists interests_topic on interests (user_id, lower(topic));

create table if not exists news_matches (
  user_id uuid not null references users on delete cascade,
  item_id text not null references news_items on delete cascade,
  topic text not null,
  reason text not null,
  created_at timestamptz not null default now(),
  primary key (user_id, item_id, topic)
);

-- The Home brief Haiku last wrote, and a hash of what it was written from.
alter table users add column if not exists brief jsonb;
alter table users add column if not exists brief_key text;

-- The conversation as the Messages API sees it (thinking, tool calls, compaction blocks), and what it has cost.
alter table chats add column if not exists messages jsonb not null default '[]';
alter table chats add column if not exists cost_cents real not null default 0;
alter table chats add column if not exists cli_session text;

-- /temp chats: used like any other while open, but no turns, topic or facts are kept, and the chat itself goes after a day.
alter table chats add column if not exists temp boolean not null default false;

-- What the user said about a followed news topic beyond its name ("only model releases"), used when judging matches.
alter table interests add column if not exists notes text not null default '';

-- Watchers and scheduled tasks. script: a bash command run in the sandbox every every_min; when its output changes, a
-- small model reads criteria and decides whether to tell the user. task: a whole Duou turn run at next_at (again every
-- every_min if set). A row is deleted when it has nothing left to do.
create table if not exists watchers (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references users on delete cascade,
  title text not null,
  kind text not null check (kind in ('script', 'task')),
  run text not null,
  criteria text not null default '',
  every_min int,
  once boolean not null default false,
  next_at timestamptz not null,
  last_output text,
  last_run timestamptz,
  last_error text,
  created_at timestamptz not null default now()
);
create index if not exists watchers_due on watchers (next_at);
-- Waiting on the PC: the check (or task) runs on the user's PC, and then_do is carried out there once the criteria are met.
alter table watchers add column if not exists on_pc boolean not null default false;
alter table watchers add column if not exists then_do text not null default '';
-- A saved login the server signs in with again when the script fails (an expired session): {login, url, state}.
alter table watchers add column if not exists relogin jsonb;

-- A chat started from a notification (a watcher, news or mail alert): what the alert said, for Duou's context.
alter table chats add column if not exists alert text;
-- The Claude subscription expiry the owner was last warned about.
alter table users add column if not exists warned_expiry text;

-- What watchers told the user, for the Home brief.
create table if not exists watch_alerts (
  id bigint generated always as identity primary key,
  user_id uuid not null references users on delete cascade,
  title text not null,
  message text not null,
  at timestamptz not null default now()
);
create index if not exists watch_alerts_user on watch_alerts (user_id, at desc);

-- Who an alert's mail came from, so the watcher can see a reply to it in Sent and stop bringing it up.
alter table mail_alerts add column if not exists address text;
alter table mail_alerts add column if not exists replied boolean not null default false;
