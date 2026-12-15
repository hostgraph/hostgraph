---
name: Bug report
about: A session that was not recorded right, or a rollback that did not put the host back
labels: bug
---

<!--
Security vulnerabilities: do not open an issue. Report them privately,
see SECURITY.md.

Before posting, review everything you paste below. `hostgraph show --json`
and the rollback output contain paths, command lines, user and host names
from your machine: remove what you do not want public.
-->

## Environment

- Distribution and version (`. /etc/os-release; echo $PRETTY_NAME`):
- Kernel (`uname -r`):
- hostgraph (`hostgraph --version`):

<details><summary><code>sudo hostgraph probe --json</code></summary>

```json

```
</details>

## What ran in the session

<!-- `hostgraph begin` and the commands you typed, or the `hostgraph trace -- ...`
command line. The smallest sequence that shows the problem is best. -->

```sh

```

## What hostgraph recorded

<details><summary><code>hostgraph show TX --json</code> (reviewed: paths and command lines)</summary>

```json

```
</details>

## The rollback

<details><summary><code>hostgraph rollback TX --dry-run</code></summary>

```

```
</details>

<!-- If you ran the rollback, paste its output and exit code (`echo $?`) too. -->

## Expected

## Actual
