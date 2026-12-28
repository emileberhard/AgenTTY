import assert from "node:assert/strict";
import { promises as fs } from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { replaceFile } from "./relay-connector.js";

test("replaceFile leaves an open copy of the old file intact", async () => {
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), "agentty-replace-file-"));
  try {
    const filePath = path.join(directory, "agentty-host-connector");
    await fs.writeFile(filePath, "old", { mode: 0o644 });
    const running = await fs.open(filePath, "r");
    try {
      await replaceFile(filePath, "new", 0o700);
      assert.equal(await running.readFile("utf8"), "old");
    } finally {
      await running.close();
    }
    assert.equal(await fs.readFile(filePath, "utf8"), "new");
    assert.equal((await fs.stat(filePath)).mode & 0o777, 0o700);
    assert.deepEqual(await fs.readdir(directory), ["agentty-host-connector"]);
  } finally {
    await fs.rm(directory, { recursive: true, force: true });
  }
});
