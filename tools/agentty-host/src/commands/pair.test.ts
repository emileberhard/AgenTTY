import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { PassThrough, Writable } from "node:stream";
import test from "node:test";
import { runPairCommand } from "./pair.js";

const publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest test";
const sessions = "https://agentty.esmadil.se/v1/pairing-sessions";

async function pair({
  args = [],
  answers,
  tailscale,
  connectorError,
  blocked = false,
  missingServer,
  username,
}: {
  args?: string[];
  answers?: string[];
  tailscale?: string;
  connectorError?: string;
  blocked?: boolean;
  missingServer?: "darwin" | "linux";
  username?: string;
} = {}) {
  const homeDirectory = await mkdtemp(join(tmpdir(), "pair-"));
  const stdin = Object.assign(new PassThrough(), { isTTY: answers !== undefined });
  let output = "";
  const stderr = new PassThrough();
  const bootstrapTokens: string[] = [];
  const qrCodes: string[] = [];
  const requests: string[] = [];
  const completions: Record<string, unknown>[] = [];
  let prompts = 0;
  let polls = 0;
  const stdout = new Writable({
    write(chunk, _encoding, done) {
      output += chunk;
      if (output.endsWith("] ")) {
        const answer = answers?.[prompts] ?? "";
        prompts++;
        queueMicrotask(() => stdin.write(answer + "\n"));
      }
      done();
    },
  });

  try {
    if (blocked) {
      await writeFile(join(homeDirectory, ".ssh"), "existing file");
    }
    const exitCode = await runPairCommand(args, { stdin, stdout, stderr }, {
      homeDirectory,
      env: { USER: "developer" },
      hostname: "agentty.local",
      platform: missingServer ?? "linux",
      sleepImpl: async () => {},
      qrRenderer: async (payload) => {
        qrCodes.push(payload);
      },
      connectorProvisioner: async ({ bootstrapToken }) => {
        bootstrapTokens.push(bootstrapToken);
        if (connectorError) {
          throw new Error(connectorError);
        }
        return { relayHostId: "relay-host-123" };
      },
      execFileImpl: async (command, argv) => {
        if (command === "ssh-keyscan") {
          if (missingServer === "linux") throw new Error("raw command failure");
          if (missingServer === "darwin") return { stdout: "" };
          return { stdout: "[127.0.0.1]:22 ssh-ed25519 AAAAHOSTKEY\n" };
        }
        if (command === "hostname") {
          return { stdout: argv[0] === "-f" ? "agentty.local\n" : "agentty\n" };
        }
        if (command === "id" && argv[0] === "-un" && username) {
          return { stdout: username };
        }
        if (command === "tailscale" && argv.join(" ") === "status --json" && tailscale !== undefined) {
          if (!tailscale) {
            throw new Error("daemon unavailable");
          }
          return { stdout: JSON.stringify({ Self: { DNSName: tailscale } }) };
        }
        throw Object.assign(new Error(command), { code: "ENOENT" });
      },
      fetchImpl: async (url, init) => {
        requests.push(`${init?.method} ${url}`);
        const session = { session_id: "session-1", expires_at_epoch_seconds: 123 };
        if (url.pathname === "/v1/pairing-sessions") {
          return Response.json({
            ...session,
            pairing_code: "ABCD-EFGH",
            qr_payload: "agentty://pair?code=ABCD-EFGH",
            host_token: "host-token",
          });
        }
        if (url.pathname === "/v1/pairing-sessions/session-1/host-status") {
          if (++polls === 1) {
            return Response.json({ ...session, status: "pending" });
          }
          assert.equal(polls, 2);
          return Response.json({
            ...session,
            status: "claimed",
            public_key: publicKey,
            connector_bootstrap: { token: "bootstrap-token", expires_at_epoch_seconds: 321 },
          });
        }
        assert.equal(url.pathname, "/v1/pairing-sessions/session-1/complete");
        completions.push(JSON.parse(String(init?.body)));
        return Response.json({ status: "completed" });
      },
    });

    assert.equal(prompts, answers?.length ?? 0);
    const error = String(stderr.read() ?? "");
    const [body] = completions;
    assert.ok(body && completions.length === 1, error);
    if (exitCode === 0) {
      assert.equal(error, "");
      assert.equal(await readFile(join(homeDirectory, ".ssh", "authorized_keys"), "utf8"), publicKey + "\n");
    }
    const files = await readdir(homeDirectory);
    return { exitCode, requests, qrCodes, bootstrapTokens, body, output, error, files };
  } finally {
    stdin.destroy();
    await rm(homeDirectory, { recursive: true, force: true });
  }
}

test("pair waits for a claim and completes without relay on a non-interactive host", async () => {
  const result = await pair();
  assert.equal(result.exitCode, 0);
  assert.deepEqual(result.qrCodes, ["agentty://pair?code=ABCD-EFGH"]);
  assert.match(result.output, /ABCD-EFGH/u);
  assert.match(result.output, /--recommended/u);
  assert.deepEqual(result.bootstrapTokens, []);
  assert.deepEqual(result.requests, [
    `POST ${sessions}`,
    `POST ${sessions}/session-1/host-status`,
    `POST ${sessions}/session-1/host-status`,
    `POST ${sessions}/session-1/complete`,
  ]);
  assert.deepEqual(result.body, {
    host_token: "host-token",
    detected_username: "developer",
    detected_username_source: "env_user",
    detected_username_suspicious: true,
    host_candidates: [
      { value: "agentty.local", kind: "local_domain", source: "os_hostname", rank: 1 },
      { value: "agentty", kind: "single_label", source: "hostname", rank: 2 },
    ],
    host_environment_flags: [],
    hostname_candidates: ["agentty.local", "agentty"],
    uses_tailscale: false,
    ssh_host_public_keys: ["ssh-ed25519 AAAAHOSTKEY"],
    relay_capable: false,
    port: 22,
    platform: "linux",
  });
});

test("--recommended provisions the connector without asking again", async () => {
  const result = await pair({ args: ["--recommended"], answers: [] });
  assert.equal(result.exitCode, 0);
  assert.deepEqual(result.bootstrapTokens, ["bootstrap-token"]);
  assert.equal(result.body.relay_capable, true);
  assert.equal(result.body.relay_host_id, "relay-host-123");
  assert.match(result.output, /relay-host-123/u);
});

test("pressing return accepts the recommended setup", async () => {
  const result = await pair({ answers: [""] });
  assert.equal(result.exitCode, 0);
  assert.deepEqual(result.bootstrapTokens, ["bootstrap-token"]);
  assert.equal(result.body.relay_capable, true);
});

test("declining full setup and accepting direct access installs only the key", async () => {
  const result = await pair({ answers: ["n", "yes"] });
  assert.equal(result.exitCode, 0);
  assert.deepEqual(result.bootstrapTokens, []);
  assert.equal(result.body.relay_capable, false);
  assert.equal(result.body.relay_host_id, undefined);
});

test("declining full setup and pressing return cancels before touching the host", async () => {
  const result = await pair({ answers: ["no", ""] });
  assert.equal(result.exitCode, 1);
  assert.deepEqual(result.files, []);
  assert.deepEqual(result.bootstrapTokens, []);
  assert.match(result.error, /cancel/iu);
  assert.deepEqual(result.body, { host_token: "host-token", error_message: result.error.trim() });
});

test("--direct-only skips the connector without prompting on a terminal", async () => {
  const result = await pair({ args: ["--direct-only"], answers: [] });
  assert.equal(result.exitCode, 0);
  assert.deepEqual(result.bootstrapTokens, []);
  assert.equal(result.body.relay_capable, false);
});

test("connector failure preserves direct access and reports the cause", async () => {
  const result = await pair({ args: ["--recommended"], connectorError: "probe failed" });
  assert.equal(result.exitCode, 0);
  assert.equal(result.body.relay_capable, false);
  assert.equal(result.body.relay_host_id, undefined);
  assert.match(result.output, /probe failed/u);
});

test("key installation failure is reported with the host metadata", async () => {
  const result = await pair({ args: ["--recommended"], blocked: true, username: "developer" });
  assert.equal(result.exitCode, 1);
  assert.deepEqual(result.bootstrapTokens, []);
  assert.match(result.error, /EEXIST|ENOTDIR/u);
  assert.equal(result.body.error_message, result.error.trim());
  assert.equal(result.body.detected_username, "developer");
  assert.equal(result.body.detected_username_source, "id_command");
  assert.equal(result.body.detected_username_suspicious, false);
  assert.deepEqual(result.body.hostname_candidates, ["agentty.local", "agentty"]);
  assert.equal(result.body.port, 22);
  assert.equal(result.body.platform, "linux");
  assert.deepEqual(result.body.ssh_host_public_keys, ["ssh-ed25519 AAAAHOSTKEY"]);
});

test("pair rejects positional pairing codes", async () => {
  const stderr = new PassThrough();
  const code = await runPairCommand(["ABCD-EFGH"], { stdout: new PassThrough(), stderr }, {
    fetchImpl: async () => { throw new Error("unexpected request"); },
    execFileImpl: async () => { throw new Error("unexpected metadata lookup"); },
  });
  assert.equal(code, 1);
  assert.match(String(stderr.read()), /ABCD-EFGH/u);
});

test("Tailscale opt-in ranks the short name ahead of MagicDNS and local addresses", async () => {
  const result = await pair({ args: ["--direct-only"], answers: ["y"], tailscale: "agentty-host.tail123.ts.net." });
  assert.equal(result.exitCode, 0);
  assert.equal(result.body.uses_tailscale, true);
  assert.deepEqual(result.body.hostname_candidates, ["agentty-host", "agentty-host.tail123.ts.net", "agentty.local", "agentty"]);
  assert.deepEqual(result.body.host_candidates, [
    { value: "agentty-host", kind: "tailscale_short", source: "tailscale_short", rank: 1 },
    { value: "agentty-host.tail123.ts.net", kind: "tailscale_fqdn", source: "tailscale_magicdns", rank: 2 },
    { value: "agentty.local", kind: "local_domain", source: "os_hostname", rank: 3 },
    { value: "agentty", kind: "single_label", source: "hostname", rank: 4 },
  ]);
});

test("declining Tailscale keeps both Tailscale names out of the pairing", async () => {
  const result = await pair({ args: ["--direct-only"], answers: ["no"], tailscale: "agentty-host.tail123.ts.net." });
  assert.equal(result.exitCode, 0);
  assert.equal(result.body.uses_tailscale, false);
  assert.deepEqual(result.body.hostname_candidates, ["agentty.local", "agentty"]);
});

test("missing MagicDNS skips the question and keeps the local candidates", async () => {
  const result = await pair({ args: ["--direct-only"], answers: [], tailscale: "" });
  assert.equal(result.exitCode, 0);
  assert.equal(result.body.uses_tailscale, false);
  assert.deepEqual(result.body.hostname_candidates, ["agentty.local", "agentty"]);
  assert.match(result.output, /MagicDNS/u);
});

test("an unavailable SSH server gives both ends recovery steps before installing a key", async () => {
  for (const missingServer of ["darwin", "linux"] as const) {
    const result = await pair({ args: ["--recommended"], missingServer });
    assert.equal(result.exitCode, 1);
    assert.match(result.error, /port 22/u);
    assert.match(result.error, missingServer === "darwin" ? /Remote Login/u : /OpenSSH Server/u);
    assert.equal(result.body.error_message, result.error.trim());
    assert.deepEqual(result.files, []);
  }
});
