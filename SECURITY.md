# Security notes

zmcp servers are meant to be driven by an AI model, so treat every tool
argument as untrusted input. This file lists what is enforced and what is not.

## Enforced defaults

- **Code execution is opt-in:** `zmcp-tickets` `verify_run`
  (`ZMCP_TICKETS_ALLOW_EXEC=1`), `zmcp-zig-docs` `zig_build` / `zig_test_file`
  (`ZMCP_ZIG_DOCS_ALLOW_RUN=1`), `zmcp-blender` (`ZMCP_BLENDER_ALLOW_EXEC=1`),
  `zmcp-godot` (`ZMCP_GODOT_ALLOW_RUN=1`).
- **Writes are opt-in** for git-hosting, database, cluster and cloud servers via
  `ZMCP_<NAME>_ALLOW_WRITE=1` (see each server's row in the README).
- **Network:** `zmcp-fetch` and `zmcp-rss` block loopback, private and
  link-local hosts and re-check every redirect. API keys are never re-sent on a
  redirect (`web_search`, `context7`).
- **Files:** `zmcp-fs`, `zmcp-markdown-render`, `zmcp-diff-render` and `zmcp-pdf`
  are confined to the working directory or a configured root.
- **Secrets in output:** `zmcp-llm`, `zmcp-aws`, `zmcp-kubernetes` and
  `zmcp-docker` redact secrets they know how to recognise. AWS calls that would
  put a secret in the process argument list are refused.
- **Gateway:** children receive only the environment their server needs, not the
  operator's whole keyring.
- **HTTP hosting:** a set-but-empty `ZMCP_HTTP_TOKEN` or a tokenless remote bind
  refuses to start.
- `ZMCP_NO_DESTRUCTIVE=1` enforces the per-tool `destructive` flag as policy.

## Known gaps

- Not every server has a write gate; the README says which do.
- `destructive` enforcement is opt-in (`ZMCP_NO_DESTRUCTIVE`), not default.
- `zmcp-fetch`, `zmcp-rss` and `zmcp-browser` do not detect DNS rebinding.
- Path confinement is realpath-based (symlinks resolved, `..` rejected,
  not-yet-existing targets resolved via their deepest existing parent) in
  `zmcp-fs`, `zmcp-pdf`, `zmcp-diff-render` (files and the `diff_git_show`
  `repo`, root `ZMCP_DIFF_ROOT`; `ZMCP_DIFF_ALLOW_ANY_REPO=1` lifts the repo
  check). Checks are path-based, so a symlink swapped in between the check and
  the operation (TOCTOU) is not prevented. `fs_remove` and `fs_rename` act on a
  symlink itself (lstat semantics) when the link is inside cwd, whatever it
  points to. `ZMCP_FS_ALLOW_OUTSIDE=1` / `allow_outside` disable fs confinement.
- Redaction is name- and pattern-based. Secrets under innocuous names or in
  free-form text can still get through in kubernetes, docker and aws output.
- Secret-named flags nested inside JSON parameter values are not inspected by
  the AWS argument policy.
- `zmcp-browser` `browser_evaluate` runs arbitrary page JavaScript; it is off
  by default and enabled only with `ZMCP_BROWSER_ALLOW_EVAL=1`
  (`ZMCP_BROWSER_NO_EVAL=1` forces it off).
- The gateway's per-server environment table is built from what each server
  reads; add anything missing with `ZMCP_GATEWAY_PASS_ENV`.

## Reporting

Please report vulnerabilities privately through the repository's GitHub
security advisories rather than a public issue.
