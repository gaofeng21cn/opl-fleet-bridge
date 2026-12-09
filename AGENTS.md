# OPL Fleet Bridge Development & Agent Instructions

`opl-fleet-bridge` (`gaofeng21cn/opl-fleet-bridge`) is the cross-platform local companion, menu bar host, and MCP execution daemon connecting One Person Lab desktop/mobile clients with local developer toolchains and approved multi-machine compute nodes.

## Ownership & Boundaries

- **Local Daemon & Explicit Policy Gate**: `opl-agent-daemon` and `modules/fleet-host` enforce explicit host admission, session authentication, and workspace boundaries. Never weaken token validation, loopback/IPC permission checks (`0600`), or remote lease isolation.
- **Credentials Out of Git**: Runtime pairing states, tokens, SSH keys, and Fleet host registries reside exclusively in user runtime state directories (`~/.local/state/opl-fleet/` or platform equivalent) and must never be committed.
- **Zero Private Disclosure**: Keep personal hostnames, LAN/Tailnet IPs, private repository names, and personal home paths out of source, fixtures, and documentation (use RFC 2606 / RFC 5737 placeholders in tests and examples).

## Local Verification

Run the affected module checks before committing or opening a pull request:

```bash
npm test
```

For macOS native host changes, also verify the Swift target builds cleanly on macOS.
