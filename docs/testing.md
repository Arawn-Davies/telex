# Testing

```
bash test/smoke.sh
```

Runs the suite against a fake ssh and needs no sshd. It runs its parts in
parallel (8 at a time; `TELEX_SMOKE_JOBS=1` runs them one by one) and prints
their output in a fixed order. `TELEX_SLOW_TESTS=1` adds the 30-second
deadline case. Four environment variables are the test seams:

- `TELEX_HOME` overrides the `~/.telex` directory (the hook reads it too).
- `TELEX_SSH` overrides the ssh executable.
- `TELEX_TMP_SUFFIX` replaces the process id in the name of the temp file
  written before a rename, so a test can predict that name.
- `TELEX_HOOK_TIMEOUT` sets the hook's time limit in seconds (default 5, valid
  values above 0 up to 60).

Tests that need one process to act while another holds a lock sequence
themselves on events (the fake ssh's attempt log, and a gate file it waits
for), not on sleeps, so a slow machine cannot fail them.

## CI

`.github/workflows/ci.yml` runs on every pull request and on pushes to `main`.
For a change that touches code or tests it runs the syntax checks and this
suite on Ubuntu and macOS with Ruby 3.1 and 3.4. A change that touches only
documentation (`*.md`, `docs/`, `LICENSE`, `*.svg`) skips the suite. A final
`ci-passed` job is green if all four suite jobs passed, or if the suite was
skipped for a documentation-only change. A ruleset on `main` requires a pull
request and a green `ci-passed` before anything merges.

The suite also checks wording in `README.md`, `docs/` and
`claude-integration/SKILL.md`, so after a documentation-only change run
`bash test/smoke.sh` locally; CI will not.
