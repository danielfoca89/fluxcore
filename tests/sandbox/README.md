# FluxCore sandbox

Functional test harness for every installer, checker, tool and workflow in
this repository. It runs the scripts inside a [bubblewrap][bwrap] sandbox and
never modifies the host: the root filesystem is an overlay with throw-away
writes, the repository is read-only, and `/run` and `/tmp` are fresh tmpfs
mounts.

[bwrap]: https://github.com/containers/bubblewrap

## Requirements

- Linux with `bwrap` (bubblewrap) 0.5 or newer
- passwordless `sudo` (the overlay needs real root)
- a Debian/Ubuntu host is assumed for the mocked package sets

External commands are replaced by stateful mocks from `mock-bin/dispatch`:
`apt`, `dpkg`, `docker`, `docker-compose`, `systemctl`, `ufw`,
`firewall-cmd`, `fail2ban-client`, `nginx`, `certbot`, `gpg`, `openssl`,
`psql`, `redis-cli`, `wg`, `crontab`, and others. Mock state and call logs
live under the work directory.

## Usage

```bash
# Run every target with mocked system commands (fast)
tests/sandbox/run.sh

# List targets
tests/sandbox/run.sh --list

# Run targets whose path matches a substring
tests/sandbox/run.sh --only apps/databases

# Let apt/dpkg really install packages (slow, network required)
tests/sandbox/run.sh --real-apt --only apps/databases/redis/install.sh

# Per-target timeout in seconds (default: 240)
SANDBOX_TIMEOUT=120 tests/sandbox/run.sh --only workflows

# Keep results somewhere else
SANDBOX_WORKDIR=/tmp/fluxcore-sandbox tests/sandbox/run.sh
```

Results are printed as `PASS`/`FAIL`/`TIMEOUT` and stored in
`$SANDBOX_WORKDIR/results.tsv`. Each target has a full log under
`$SANDBOX_WORKDIR/logs/`.

## Mocked vs real APT

Default mode mocks package installation. That exercises the script logic but
does not create the files or service users that a package would normally
install; the runner seeds the few paths needed by the native installers.

`--real-apt` replaces the host's APT sources with the official Debian trixie
repositories **inside the sandbox only** and lets `apt-get` run for real.
Service startup is blocked with `/usr/sbin/policy-rc.d`, and all filesystem
writes still go to the overlay.

## Adding a target

Add one line in `run.sh`:

```bash
add_target "apps/example/install.sh" "answer-key" "--optional --args"
```

If the script reads from stdin, add a matching case in `answer_file()`.
`FORCE_YES=1` already answers the shared `confirm_action` prompt.

## Safety

- The repository is bind-mounted read-only.
- Writes to `/`, `/etc`, `/opt`, `/usr`, `/var` go to the overlay and are
  discarded when the target exits.
- Host state is never modified; only `$SANDBOX_WORKDIR` is writable from the
  host side.
