# Testing

```
bash test/smoke.sh
```

Runs the suite against a fake ssh and needs no sshd. It runs its parts in
parallel (8 at a time; `TELEX_SMOKE_JOBS=1` runs them one by one) and prints
their output in a fixed order. `TELEX_SLOW_TESTS=1` adds the 30-second
deadline case. Two environment variables are the test
seams: `TELEX_HOME` overrides the `~/.telex` directory and `TELEX_SSH`
overrides the ssh executable.
