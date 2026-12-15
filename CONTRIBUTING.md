# Contributing

Thanks for helping with freewrt. A few ground rules keep the firmware
reviewable and safe to run on real routers.

## Before you start

- For a new feature or a behaviour change, open an issue first and describe
  what you want to change and why. Small fixes (typos, comments, an obvious
  bug with a test) can go straight to a pull request.
- One change per pull request. Keep it small enough to review in one sitting.

## Tests

The test suite is [bats](https://github.com/bats-core/bats-core) and runs
without a router:

```sh
bats -r tests/bats
```

CI runs the same suite on every pull request. A change that touches
behaviour needs a test that fails without it and passes with it.

## Commit messages

Write them in English, imperative mood, one short subject line:

```
freewrt-vpn: pin OpenVPN server addresses to the WAN
```

Add a body when the reason is not obvious from the diff — what broke, what
the change does about it, and how you verified it.

## Code style

- Shell scripts target BusyBox `ash` on OpenWrt; keep them POSIX.
- Comments and test names are in English. Runtime log messages are kept in
  Chinese for now (changing them would break log matching on installed
  routers), so do not translate log strings in passing.
- Never commit credentials, real server addresses, or anything identifying
  a specific deployment.
