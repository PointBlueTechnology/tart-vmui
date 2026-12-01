# Security policy

## Reporting a vulnerability

Please report security issues privately, not in public issues:

- Use GitHub's private vulnerability reporting: the **Security** tab of this
  repository, then **Report a vulnerability**.
- Or email **info@pointbluetech.com** with "tart-vmui security" in the subject.

Include the version (`vmui version`, or the release tag), what you found, and
steps to reproduce. We aim to acknowledge reports within a few business days.

## Supported versions

Fixes go into the latest release only.

## Scope

tart-vmui is designed to give whatever drives it full control of a VM's user
interface, so "an MCP client can click and type in the VM" is expected behavior,
not a vulnerability. See [Security considerations](README.md#security-considerations)
for the trust model. In scope, for example:

- a way for tool arguments to run commands on the host, or anything inside the
  VM other than the `vmui` helper and the documented macOS commands
- a malformed MCP message that crashes the server or makes it misbehave
- the helper acting on a different app, element or key combination than requested
