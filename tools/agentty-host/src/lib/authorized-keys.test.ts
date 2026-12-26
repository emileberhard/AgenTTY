import assert from "node:assert/strict";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { installAuthorizedKey } from "./authorized-keys.js";

test("installAuthorizedKey appends once and stays idempotent by key blob", async () => {
  const homeDirectory = await mkdtemp(path.join(os.tmpdir(), "agentty-host-"));
  const first = "ssh-ed25519 AAAA first";
  const other = "ssh-ed25519 BBBB second";
  try {
    await installAuthorizedKey(first, { homeDirectory });
    const appended = await installAuthorizedKey(other, { homeDirectory });
    assert.equal(appended.alreadyPresent, false);

    const repeated = await installAuthorizedKey("ssh-ed25519 AAAA renamed", { homeDirectory });
    assert.equal(repeated.alreadyPresent, true);
    const contents = await readFile(path.join(homeDirectory, ".ssh", "authorized_keys"), "utf8");
    assert.equal(contents, `${first}\n${other}\n`);
  } finally {
    await rm(homeDirectory, { recursive: true, force: true });
  }
});
