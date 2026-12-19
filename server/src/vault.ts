// Placeholders like &location& or &billing.card.number& stand in for data the model must not see.
// The model writes them in tool calls; they are filled in just before the tool runs and the
// real values are scrubbed from whatever comes back.

export interface Vault {
  values: Map<string, string>;
  /** Looser matches to scrub, like the same coordinates printed with other precision. */
  near: [RegExp, string][];
}

/** Flattens nested secrets into dotted names: {billing: {card: {number}}} gives billing.card.number. */
export function makeVault(secrets: Record<string, unknown>): Vault {
  const values = new Map<string, string>();
  const walk = (v: unknown, name: string) => {
    if (v && typeof v === "object") for (const [k, x] of Object.entries(v)) walk(x, name ? `${name}.${k}` : k);
    else if (v != null && String(v)) values.set(name, String(v));
  };
  walk(secrets, "");
  return { values, near: [] };
}

/** The phone's position as &location& ("lat,lon"), &location.lat& and &location.lon&. */
export function locationVault(loc?: { lat?: number; lon?: number }): Vault {
  if (typeof loc?.lat !== "number" || typeof loc.lon !== "number") return makeVault({});
  const [lat, lon] = [loc.lat.toFixed(5), loc.lon.toFixed(5)];
  const v = makeVault({ location: `${lat},${lon}` });
  v.values.set("location.lat", lat);
  v.values.set("location.lon", lon);
  // shortcut: scrubs numbers that match to 2 decimals (about 1 km); place names in results still give the area away.
  // Truncated, not rounded: any longer form of the number starts with these digits.
  const coarse = (x: number) => new RegExp(`-?\\b${(Math.trunc(Math.abs(x) * 100) / 100).toFixed(2).replace(".", "\\.")}\\d*`, "g");
  v.near.push([coarse(loc.lat), "&location.lat&"], [coarse(loc.lon), "&location.lon&"]);
  return v;
}

/** One vault from several, like the location and the user's saved secrets. */
export function mergeVaults(...vaults: Vault[]): Vault {
  return { values: new Map(vaults.flatMap((v) => [...v.values])), near: vaults.flatMap((v) => v.near) };
}

/** Replaces known placeholders in every string of a tool call's input. Unknown ones stay as written. */
export function fill(input: unknown, vault: Vault): unknown {
  if (typeof input === "string") return input.replace(/&([\w.]+)&/g, (m, name: string) => vault.values.get(name) ?? m);
  if (Array.isArray(input)) return input.map((x) => fill(x, vault));
  if (input && typeof input === "object") return Object.fromEntries(Object.entries(input).map(([k, x]) => [k, fill(x, vault)]));
  return input;
}

/** Takes the real values back out of text the model will read. Longest first, so parts of a value don't break it. */
export function scrub(text: string, vault: Vault): string {
  let out = text;
  // Short values (a CVC, a flat number, a country code) aren't scrubbed: they'd turn every matching digit or letter pair
  // in the output into a placeholder, garbling it and showing the model the value anyway.
  const long = [...vault.values].filter(([, value]) => value.length >= 5);
  for (const [name, value] of long.sort((a, b) => b[1].length - a[1].length)) out = out.split(value).join(`&${name}&`);
  for (const [re, tag] of vault.near) out = out.replace(re, tag);
  return out;
}

/** The vault tools may fill from: saved cards only once pay approved them, and login passwords never (log_in types those). */
export const withCards = (vault: Vault, paid: Set<string>): Vault => ({
  values: new Map(
    [...vault.values].filter(([k]) => {
      const [kind, label, field] = k.split(".");
      if (kind === "billing") return paid.has(label!);
      return kind !== "passwords" || field === "site" || field === "username";
    }),
  ),
  near: vault.near,
});
