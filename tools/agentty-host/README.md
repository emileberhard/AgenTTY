# `@agentty-app/pair`

Small bootstrap CLI for pairing a host with AgenTTY.

## Usage

```bash
npx -y @agentty-app/pair
npx -y @agentty-app/pair --recommended
npx -y @agentty-app/pair --direct-only
```

The only command, `pair`, also runs by default. It:

1. creates a pairing session and shows a QR code and short code, offering the
   host's Tailscale MagicDNS name when Tailscale is installed;
2. waits for AgenTTY to claim the session, then asks for Full AgenTTY Setup or
   Direct Connection Only before changing the host;
3. authorizes the claimed SSH public key for the current user and collects the
   host's public keys from the local `sshd`;
4. installs the persistent relay connector, only for Full AgenTTY Setup, and
   finalizes the session with the host's metadata.

Pairing options:

- `--recommended` - explicitly use Full AgenTTY Setup with fallback relay access
- `--direct-only` - skip the persistent relay connector and use direct SSH only

## Local development

```bash
bun test
bun run build
bun ./bin/agentty-host.js
```

Release packages download the matching tag's checksum-verified connector from
the AgenTTY GitHub release. Untagged development builds use the mutable runtime
host. `AGENTTY_BACKEND_URL` selects your relay;
`AGENTTY_HOST_RUNTIME_ASSET_BASE_URL` selects an operator's `latest.json` base.
A tagged package requires that manifest's runtime_version to equal its tag.
