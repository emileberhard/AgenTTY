import assert from "node:assert/strict";
import test from "node:test";
import { resolveBaseUrl } from "./config.js";

test("resolveBaseUrl accepts a valid override", () => {
  assert.equal(
    resolveBaseUrl({ AGENTTY_BACKEND_URL: "http://127.0.0.1:5012" }).toString(),
    "http://127.0.0.1:5012/"
  );
});

test("resolveBaseUrl accepts a local IPv6 override", () => {
  assert.equal(
    resolveBaseUrl({ AGENTTY_BACKEND_URL: "http://[::1]:5012" }).toString(),
    "http://[::1]:5012/"
  );
});

test("resolveBaseUrl ignores the retired relay override", () => {
  assert.equal(
    resolveBaseUrl({ AGENTTY_NOTIFY_RELAY_URL: "http://127.0.0.1:5012" }).toString(),
    resolveBaseUrl({}).toString()
  );
});

test("resolveBaseUrl rejects non-local http overrides", () => {
  assert.throws(
    () => resolveBaseUrl({ AGENTTY_BACKEND_URL: "http://example.com" }),
    /AGENTTY_BACKEND_URL/u
  );
});

test("resolveBaseUrl rejects invalid overrides", () => {
  assert.throws(
    () => resolveBaseUrl({ AGENTTY_BACKEND_URL: "ftp://example.com" }),
    /AGENTTY_BACKEND_URL/u
  );
});
