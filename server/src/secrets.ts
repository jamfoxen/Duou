// The user's secrets: cards under billing, logins under passwords, places like "home" under addresses, API keys under keys. Each entry is a few
// named fields, sealed with AES-256-GCM under DUOU_SECRET_KEY, so a database dump alone gives nothing away.
// Models only ever see placeholders like &passwords.tamo.password& (see vault.ts).
import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";
import { sql } from "./db.ts";
import { makeVault, type Vault } from "./vault.ts";

export const KINDS = ["billing", "passwords", "addresses", "keys"] as const;
export type Kind = (typeof KINDS)[number];

function key(): Buffer {
  const k = Buffer.from(process.env.DUOU_SECRET_KEY ?? "", "base64");
  if (k.length !== 32) throw new Error("DUOU_SECRET_KEY isn't set: put the output of `openssl rand -base64 32` in server/.env");
  return k;
}

/** iv (12 bytes) + tag (16) + ciphertext, base64. */
export function seal(plain: string, k = key()): string {
  const iv = randomBytes(12);
  const c = createCipheriv("aes-256-gcm", k, iv);
  const body = Buffer.concat([c.update(plain, "utf8"), c.final()]);
  return Buffer.concat([iv, c.getAuthTag(), body]).toString("base64");
}

export function unseal(sealed: string, k = key()): string {
  const b = Buffer.from(sealed, "base64");
  const d = createDecipheriv("aes-256-gcm", k, b.subarray(0, 12));
  d.setAuthTag(b.subarray(12, 28));
  return Buffer.concat([d.update(b.subarray(28)), d.final()]).toString("utf8");
}

/** Labels and field names become placeholder parts, so they keep to letters, digits and _. */
export const slug = (s: string) =>
  s
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "_")
    .replace(/^_|_$/g, "")
    .slice(0, 40);

async function rows(userId: string) {
  const r = await sql()<{ kind: Kind; label: string; data: string }[]>`
    select kind, label, data from secrets where user_id = ${userId} order by kind, label`;
  return r.map((x) => ({ kind: x.kind, label: x.label, fields: JSON.parse(unseal(x.data)) as Record<string, string> }));
}

/** For the app: what's saved, with a hint to tell entries apart, never the values. */
export async function listSecrets(userId: string) {
  return (await rows(userId)).map(({ kind, label, fields }) => ({
    kind,
    label,
    fields: Object.keys(fields),
    hint:
      kind === "billing"
        ? fields.number
          ? `•••• ${fields.number.replace(/\s/g, "").slice(-4)}`
          : (fields.name ?? "")
        : kind === "addresses"
          ? (fields.city ?? "")
          : kind === "keys"
            ? (fields.notes ?? "")
            : (fields.username ?? ""),
  }));
}

/** Saves an entry. With merge, the given fields replace only those, and the rest stay as they were (the app never has the values). */
export async function saveSecret(userId: string, kind: Kind, label: string, fields: Record<string, string>, merge = false) {
  if (merge) {
    const [old] = await sql()<{ data: string }[]>`select data from secrets where user_id = ${userId} and kind = ${kind} and label = ${label}`;
    if (old) fields = { ...(JSON.parse(unseal(old.data)) as Record<string, string>), ...fields };
  }
  await sql()`insert into secrets (user_id, kind, label, data) values (${userId}, ${kind}, ${label}, ${seal(JSON.stringify(fields))})
    on conflict (user_id, kind, label) do update set data = excluded.data, updated_at = now()`;
}

/** One entry's fields, for the server's own use (log_in), never for a model. */
export async function secretFields(userId: string, kind: Kind, label: string) {
  const [r] = await sql()<{ data: string }[]>`select data from secrets where user_id = ${userId} and kind = ${kind} and label = ${label}`;
  return r ? (JSON.parse(unseal(r.data)) as Record<string, string>) : null;
}

export async function deleteSecret(userId: string, kind: Kind, label: string) {
  await sql()`delete from secrets where user_id = ${userId} and kind = ${kind} and label = ${label}`;
}

/** Every secret as a placeholder: {billing: {visa: {number}}} gives &billing.visa.number&. Empty if none are saved. */
export async function secretsVault(userId: string): Promise<Vault> {
  const [{ n }] = await sql()<{ n: number }[]>`select count(*)::int as n from secrets where user_id = ${userId}`;
  if (!n) return makeVault({});
  const tree: Record<string, Record<string, Record<string, string>>> = {};
  for (const { kind, label, fields } of await rows(userId)) (tree[kind] ??= {})[label] = fields;
  return makeVault(tree);
}
