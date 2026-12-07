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
