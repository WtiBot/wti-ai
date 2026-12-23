# Worker hardening acceptance candidate

Run these independent checks from a clean, reviewed commit on a disposable,
credential-free Debian amd64 host. Do not run a PR copy as trusted code.
The basic container test has no dependency on this directory.

    tools/worker-hardening/gate selftest
    tools/worker-hardening/gate offline "$TRUSTED_CACHE"
    tools/worker-hardening/gate cleanup-check "$FULL_CONTAINER_ID"

Use Bash, coreutils, util-linux, bubblewrap, OpenJDK 21 and enabled nested
user and network namespaces. Run as a dedicated unprivileged worker from
a clean login with ordinary stdio and no inherited extra descriptors.
The host /usr and system Java configuration must be trusted and secret-free.
The offline command never fetches dependencies. Set TRUSTED_CACHE to the
absolute directory above modules-2. A separate trusted seeder should resolve
the following Maven Central artifacts using approved verification metadata
and export an immutable snapshot from its Gradle caches directory.

* org.apache.groovy:groovy:4.0.26
* org.apache.ivy:ivy:2.5.3

Review SHA-256 pins in gate independently before adoption. SHA-1 directories
only locate files. Reject symlinks below the cache root. Only the two files
are mounted, and SHA-256 is checked inside the namespace before Java starts.
As a negative test, change one byte in a disposable copy and require nonzero
exit before any PASS line. Never edit the trusted cache.

The fixture uses the JARs directly. It verifies a writable empty Gradle home
in disposable tmpfs, a read-only cache, working Groovy and Ivy, a failed
numeric TEST-NET connection and the specific unresolved synthetic dependency.
The inner network namespace has only loopback and no effective capabilities.
A timeout or missing prerequisite fails the check. A resolver miss alone
would not prove isolation. This tests a fixed fixture only. It does not
execute arbitrary builds or demonstrate Gradle metadata reuse.

The standalone cleanup-check always prints unknown and exits 2. It cannot
certify production cleanup and never calls Podman. A container can be absent
in another store while still running in its original one. Selftest models
status codes separately and checks this wrong-store case through the CLI.

Before enabling cleanup verification, the trusted launcher must record the
full container ID, local engine identity, owning UID and store identity in
a protected creation receipt. Independently verify all fields against the
actual local runtime and pin that context throughout the query. Reject
ambient connection overrides. Missing evidence, mismatches and storage
errors must return unknown and quarantine the job. Never prune.

## Before production

* Sys should pin the reviewed source commit, toolchain image by digest,
  Gradle distribution checksum, locks and signed seed manifest outside the
  checkout. Verify before launch, disable pulls and reject drift. Export
  compatible modules-2 metadata without locks or gc.properties. Never import
  init scripts, credentials, writable caches or outputs from untrusted jobs.
* Use separate ephemeral CI and worker VMs, distinct non-root accounts,
  storage, workspaces and mount namespaces. CI credentials stay on the
  controller. Deliver only a reviewed source snapshot and verified seed
  read-only to the worker. Use private scratch for outputs. No shared home,
  host sockets, devices, agent forwarding or ambient secrets.
* Deny worker egress at the VM boundary including DNS, IPv6 and metadata.
  Use rootless containers with network none, read-only root, dropped
  capabilities, no new privileges and fresh tmpfs for HOME and
  GRADLE_USER_HOME. Set GRADLE_RO_DEP_CACHE to the immutable seed and run
  preinstalled Gradle with --offline --no-daemon. Keep seeding on a separate
  trusted runner with restricted repository access.
* Add Spock coverage for real offline Gradle resolution, cache misses and
  cross-job isolation. Repeat the controls on the production image, exercise
  real Podman cleanup failures and verify VM disposal before rollout.

## Real Gradle cache check

From the repository root on a disposable Debian amd64 worker run

    tools/worker-hardening/gradle-proof /absolute/path/gradle-8.14.3-bin.zip

Use the official binary ZIP from https://downloads.gradle.org/distributions/gradle-8.14.3-bin.zip
(the script verifies its SHA-256), unzip, a complete Debian JDK 21 including
javac, net-tools ifconfig and the namespace prerequisites above. Optional
second and third arguments select a trusted ifconfig binary and JDK directory.
Only use reviewed local tools. The namespace setup uses ifconfig to enable
loopback, then drops capabilities before invoking the fixture. No external
repository, image pull, credentials or preexisting cache is needed at runtime.

This standalone check matches the Gradle and Java versions of the build
stage at 18369c5617a336ba1a9eab9b49550e5f37f1b45f and reuses the synthetic
Proof source at 01032258dd9f9e4ba55f905fa32ef35516a602a9. It exercises
neither the OCI image nor the checkout workflow. Each phase gets a new
network namespace with only loopback, a numeric no-route assertion inside
Gradle and a new tmpfs project, home and writable Gradle user home.

1. Seed Gradle from a temporary loopback-only Maven endpoint serving a
   synthetic marker JAR. Export only modules-2 files and metadata.
2. Mount that snapshot read-only at GRADLE_RO_DEP_CACHE. Resolve version 1
   with --offline, check the resolved file path and marker contents, build
   and execute Proof. Require synthetic-ok.
3. In another fresh environment require Gradle's specific offline cache miss
   for version 2. An unrelated build failure fails the check.

This proves reuse for one synthetic artifact. Production seed provenance,
full project dependency coverage and live image isolation remain open.

## PR #1 integration blocker

Keep all secret material outside model and shell reach, including environment,
mounted files, command arguments and readable process state. Require a separate
trusted broker before integration. Host lifecycle logs should contain only
allowlisted status fields. Exclude raw transcripts, prompts, tool output,
stdout and stderr, including failure and debug paths. This fixture supplies
no broker and does not authorize live jobs.
