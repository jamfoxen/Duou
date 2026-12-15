import assert from "node:assert/strict";
import { test } from "node:test";
import { fill, locationVault, makeVault, scrub } from "./vault.ts";

test("nested secrets fill in and scrub out", () => {
  const v = makeVault({ billing: { visa: { card_number: "4111111111111111", name: "J Doe" } } });
  assert.deepEqual(fill({ command: "pay --card &billing.visa.card_number& &nope&", n: 3 }, v), { command: "pay --card 4111111111111111 &nope&", n: 3 });
  assert.equal(scrub("charged 4111111111111111 for J Doe", v), "charged &billing.visa.card_number& for &billing.visa.name&");
});

test("location scrubs at other precisions too", () => {
  const v = locationVault({ lat: 54.687213, lon: -25.279734 });
  assert.equal(fill("lat=&location.lat&&lon=&location.lon&", v), "lat=54.68721&lon=-25.27973");
  assert.equal(scrub('{"lat":"54.6872","lon":"-25.28","at":"54.68721,-25.27973"}', v), '{"lat":"&location.lat&","lon":"-25.28","at":"&location&"}');
  assert.equal(locationVault(undefined).values.size, 0);
});

test("short values aren't scrubbed, so output stays readable", () => {
  const v = makeVault({ billing: { visa: { cvc: "123" } }, addresses: { home: { apartment: "4", country: "LT", street: "Gedimino 9" } } });
  assert.equal(scrub("RESULT: 4 files, 1234 bytes, Gedimino 9", v), "RESULT: 4 files, 1234 bytes, &addresses.home.street&");
});
