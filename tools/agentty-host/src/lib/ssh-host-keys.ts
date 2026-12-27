import { execFile as nodeExecFile } from "node:child_process";
import { promisify } from "node:util";
import { isCodeError } from "./error-utils.js";
import type { ExecFileLike, HostMetadata } from "./types.js";

const execFileAsync = promisify(nodeExecFile) as ExecFileLike;

const DEFAULT_SCAN_TIMEOUT_SECONDS = 5;
const DEFAULT_KEY_TYPES = "rsa,ecdsa,ed25519";

export async function collectLocalSSHHostPublicKeys(
  { port, platform }: Pick<HostMetadata, "port" | "platform">,
  execFileImpl: ExecFileLike = execFileAsync
): Promise<string[]> {
  const recovery = platform === "macos"
    ? "In System Settings > General > Sharing, turn on Remote Login and allow this user."
    : "Install OpenSSH Server and start the ssh or sshd service.";
  const unavailable = `No SSH host key was available on 127.0.0.1 port ${port}. ${recovery} Then run pairing again.`;
  const result = await execFileImpl("ssh-keyscan", [
    "-T",
    String(DEFAULT_SCAN_TIMEOUT_SECONDS),
    "-p",
    String(port),
    "-t",
    DEFAULT_KEY_TYPES,
    "127.0.0.1",
  ]).catch((error: unknown) => {
    if (isCodeError(error, "ENOENT")) {
      throw new Error("Install the OpenSSH client tools so ssh-keyscan is available, then run pairing again.");
    }
    throw new Error(unavailable);
  });

  const publicKeys = result.stdout
    .split(/\r?\n/u)
    .map((line) => line.trim())
    .filter((line) => line.length > 0 && !line.startsWith("#"))
    .map((line) => {
      const parts = line.split(/\s+/u);
      return parts.length >= 3 ? `${parts[1]} ${parts[2]}` : null;
    })
    .filter((value): value is string => value !== null);

  const deduplicatedPublicKeys = Array.from(new Set(publicKeys));
  if (deduplicatedPublicKeys.length === 0) {
    throw new Error(unavailable);
  }

  return deduplicatedPublicKeys;
}
