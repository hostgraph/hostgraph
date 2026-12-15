# Security policy

hostgraph runs as root and changes the host it runs on, so security
reports matter even in the alpha.

## Reporting a vulnerability

Please report vulnerabilities **privately**, through GitHub's private
vulnerability reporting: on
[github.com/hostgraph/hostgraph](https://github.com/hostgraph/hostgraph),
open the **Security** tab and choose **Report a vulnerability**. Do not
open a public issue, pull request or discussion for it.

Include what you ran, what happened, the hostgraph version
(`hostgraph --version`), the distribution and the kernel (`uname -r`). If
the report needs a session's record (`hostgraph show TX --json`), review
it first: it contains paths, command lines and the host name.

## Supported versions

hostgraph is alpha software. Only the latest release gets fixes; there are
no backports to earlier releases.

## Scope

Until sessions for AI agents arrive, hostgraph's threat model is mistakes,
not adversaries: a session is a person, a script or a configuration tool
that may do the wrong thing but does not try to defeat hostgraph. Its guard
of its own state directory is a safety guard, not enforcement, and a root
session can stop the supervisor (the session's supervised syscalls then
fail). These are known and documented in [CLAUDE.md](CLAUDE.md) (Threat
model) and `docs/notes.md` (Known gaps). Reports about them are still
welcome when they show something the documentation does not say.
