# Security Policy

## Supported Versions

Only the latest release on the `main` branch (`v0.1.0` and newer) receives security updates.

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues.**

If you discover a security issue — such as arbitrary path traversal in session export, unintended screen capture leakage, unsafe input injection outside the bound window, or local control server privilege escalation — please report it privately via **GitHub Security Advisories** (`Security` tab → `Report a vulnerability`) or open a private report directly with the maintainer.

Please include:

- Affected component (`AgentCaptureCLI`, `AgentScreenStudioApp`, `mcp-server`, `planner`, or `renderer`)
- macOS version and chip architecture
- Clear reproduction steps or proof-of-concept
- Potential impact assessment

## Privacy & Permission Design Principles

- **Screen Recording** is used exclusively when a user or authorized MCP session explicitly starts recording a selected window, display, or region. No background polling or hidden capture is performed.
- **Accessibility & Input Dispatch** (`CGEvent` / `AXUIElement`) enforces window-level bounds verification, occlusion checks, and focused-window checks before dispatching pointer or keyboard input.
- **Local Control Server** binds strictly to loopback (`127.0.0.1`) with an ephemeral per-launch bearer token.
- **Mask Protection**: Sessions containing static privacy `mask` tracks fail closed (`UNVERIFIED_MASK_AFTER_GEOMETRY_CHANGE`) if unverified geometry scaling or epoch shifts occur.
