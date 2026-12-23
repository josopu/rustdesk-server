## Windows signed-in compatibility build

Use the **compat** workflow releases for this fork. A plain Cargo build of the
root directory is the upstream server, without the overlay.

The fork integrates the native RustDesk TCP handshake for signed-in clients.
It uses the server's existing signing key and hbb_common transport. The server
does not authenticate address book users or grant passwordless access.
The API service remains separate. Never send account logins over an untrusted
network. Use HTTPS or an end-to-end private tunnel.

### Builds

- The scheduled workflow checks upstream at 04:21 UTC each day. The preview
  uses the latest upstream master. Release packages use the latest official
  numeric release tag. The upstream checkout is fresh for each new build.
  This avoids merging upstream workflow changes into the deployment pipeline.
- The overlay checks its expected insertion points and stops for review if
  the transport changes or upstream adds a key exchange.
- The Windows runner runs Cargo compatibility tests and black-box checks for
  signed-in and signed-out lookups, malformed exchanges and two-way relay.
  The preview checks the portable Rust library on Ubuntu, independently of
  the release. Preview binaries are never published. Check Actions for failed builds.
- For a local build, check out an official release with its submodules into a
  separate clean directory, run `python compat/apply.py <directory>` from this
  fork, then run `cargo build --release --locked --bin hbbs --bin hbbr` and
  `cargo test --release --locked --lib signed_in_tests` there. For testing,
  install PyNaCl 1.6.2 in an isolated Python environment. Run
  `python compat/smoke.py <directory>/target/release` on an isolated Windows
  host with temporary ports 31215–31219 blocked from remote clients. Run `python operations/registered.py <directory>/target/release`
  under the same isolation for a disposable peer registration, an encrypted
  reply from a real lookup, and a relay request metadata check. The
  relay test uses a local interface because loopback is the relay console.
  No real client secrets are needed.

### Optional Windows updater

The scripts under operations are intended for an existing, restricted server
installation. Review paths, service names, the firewall group and port numbers
before use. Keep the maintenance directory writable only by administrators and
SYSTEM. The local settings file, runtime, signing key and database are never
part of the source tree.

Keep `Update.ps1`, `probe.py`, a copy of `compat/smoke.py`, a `stage` directory
and a `packages` directory with the isolated Python dependencies under
`maintenance/`, adjacent to the service executables. Use a protected
`settings.json` there containing `repository` (owner/name), `commit` (the
approved full fork SHA), `privateAddress` (a local IP), `python` (absolute
executable path), and `databaseDirectory` (the ID service account registry
directory). `acceptedTag` can retain an already verified deployment after a
documentation-only commit. It never allows an unverified download. The host
must have a registered `RustDeskPrivateUpdater` Application event source.

The updater checks the upstream release, approved workflow commit, GitHub
Actions release author, successful Windows build and publication jobs and SHA-256 asset digests. A different
workflow revision requires explicit local review and pinning. An established RustDesk TCP session defers updates. A direct UDP session
between two other hosts cannot be observed by the server. It backs up executables and the stopped
registry, leaving the server signing key in place. Direct desktop access and
the address book are separate services. A failed health check restores the
previous binaries and registry and pauses further updates.

Run `Update.ps1 -CheckOnly` to validate a new package without installing it.
Run `Update.ps1 -Rollback` when idle to restore the previous snapshot, including
the registry as of the backup. If already rolled back, inspect the status log
before removing the local paused flag. Test transaction logic with
`Test-Update.ps1` in a disposable Windows environment. Monitor Windows
Application events and GitHub workflow failures. GitHub may suspend scheduled
runs on inactive public repositories, which the updater reports locally.

Protocol references include the RustDesk client, upstream hbb_common and
[kamuzon's interoperability work](https://github.com/kamuzon/rustdesk-server/tree/secure-tcp-oss).
The overlay uses a separate fail-closed handshake implementation and tests.
