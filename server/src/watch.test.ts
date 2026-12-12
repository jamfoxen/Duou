import assert from "node:assert/strict";
import { test } from "node:test";
import { checkWatch } from "./watch.ts";

test("watchers need something to run and a sane schedule", () => {
  assert.throws(() => checkWatch("script", "", 10), /run is required/);
  assert.throws(() => checkWatch("script", "curl x", null), /needs every_minutes/);
  assert.throws(() => checkWatch("script", "curl x", 2), /at least 5/);
  assert.throws(() => checkWatch("task", "check the forum", 10), /at least 30/);
  checkWatch("task", "check the forum", null); // a one-time task
  checkWatch("script", "curl x", 60);
});

test("waiting on the PC: checks there can run every minute, and then belongs to a script", () => {
  checkWatch("script", "ls ~/Downloads", 1, true, "move it to Projects");
  assert.throws(() => checkWatch("script", "ls ~/Downloads", 1), /at least 5/);
  assert.throws(() => checkWatch("task", "tidy Downloads", 30, true, "then this"), /then is for a script/);
  assert.throws(() => checkWatch("task", "tidy Downloads", 10, true), /at least 30/);
});
