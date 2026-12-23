# Tower CI first job

This directory holds an inactive manual workflow and its standalone verification command. The proof checks out a reviewed synthetic Git commit, builds a Java 21 JAR with Gradle offline and runs the compiled class. The build receives the fixture through stdin. No checkout, agent credentials or host engine socket is mounted into the container.

## Verify locally

Run from the repository root. `bash tools/tower/ci/verify.sh --fixture` exercises the synthetic checkout and compiler in a temporary directory. It uses Gradle when installed and otherwise reports a JDK-only proof. The container path always requires Gradle. With a preloaded approved toolchain:

```bash
bash tools/tower/ci/verify.sh --image "$IMAGE_AT_DIGEST"
```

Supply an immutable, fully qualified registry reference. The image must provide Bash, Git, coreutils, JDK 21 and Gradle on PATH for an arbitrary non-root UID. The runner requires Bash, Git, jq and local rootless Podman with CPU, PID and memory limits available. The workload has a read-only root filesystem, writable temporary storage and disabled networking. Its fresh Gradle home starts empty. No wrapper, plugins from a registry, package installs, uploads or shared caches are required. On a disposable hosted runner `--pull` explicitly stages that exact public digest before the offline phase. The Tower path only inspects a preloaded image.

## Enable the hosted proof after approval

1. Select a private, non-fork repository and approved maintainer. Copy this directory into that repo at the same path, and copy `tower-ci-smoke.yml` into `.github/workflows/`. Review both copies and the scripts. The manual workflow must exist on the default branch and at the selected protected ref. Restrict workflow/ref changes to trusted maintainers. Do not configure job secrets.
2. Set repository variables `SMOKE_REPOSITORY` (owner/name), `SMOKE_REF` (full protected ref), `SMOKE_OPERATOR` (GitHub login), and `SMOKE_IMAGE` (reviewed public image reference at digest). A hosted proof can use the upstream Gradle/JDK base before a worker image is ready. One candidate from worker-image review is `docker.io/library/gradle@sha256:21bd311ed01360c189b8870c6b6e988199ff10f72d445d02fb39d3cff9da91d7`. Independently verify the intended image and architecture before selecting it. Leave `SMOKE_TOWER_ENABLED` unset for this trial.
3. After separate approval, dispatch once from the protected ref, supply its independently reviewed full SHA, and select **hosted**. The job requires a GitHub-hosted Ubuntu VM, verifies workflow and checkout SHAs, and downloads its sparse checkout with a read-only token and credential persistence disabled. Runner control, action/checkout downloads and staging the pinned public image need HTTPS. Only the actual container build runs with networking disabled. Verify the expected hosted runner assignment and PASS lines, then verify the job completed and GitHub released the disposable VM.

## One approved Tower run

Use a fresh disposable VM with a non-admin worker, its own rootless Podman store, sufficient subids and delegated cgroups. Run the runner in the VM, independently of the live agent container. Verify the runner release, worker identity, preloaded image, mount and network policies from the controller. Deny inbound traffic and egress to Tower, household LAN, tailnet and metadata on IPv4 and IPv6. Permit scoped DNS/time, GitHub Actions control, logs, checkout and action downloads. Review the current GitHub endpoint list and CNAME dependencies. Shared domains cannot enforce per-repository isolation. Keep other data, credentials, sockets, devices and host directory shares outside the guest.

After separate enrollment approval set `SMOKE_WORKER_LOGIN` and temporarily set `SMOKE_TOWER_ENABLED=yes`. Dispatch **tower** and check actor, private repo, protected ref, exact run SHA, job and attempt 1. Verify no competing eligible workflow. Labels route jobs and do not authorize them. Configure a repository-scoped JIT runner with exactly the requested custom routing label `tower-wti-ci-<run-id>` from the authorized operator session. The administrative credential stays outside the VM. Deliver only transient JIT configuration privately at startup. Use one foreground runner for one job, expire after ten minutes if unclaimed, and clear the enable variable after use. Both targets share a concurrency group. GitHub may replace a pending run, so dispatch one at a time.

## Acceptance and teardown

Require one successful job on the intended runner, the approved workflow and image digest, container removal, fixture tree `f2013296c2b3673781281284b3f8f789872fc3d2`, checkout `7256ba9b47733ca7297977b388374ced146189bf`, and `build=gradle-offline result=synthetic-ok`. A skipped job, a local compiler-only pass or a missing cleanup receipt is insufficient. For Tower, independently record the controller's VM and runner IDs, runner version and image identity. On success, failure, cancellation or timeout, check that the runner registration is gone, remove any orphan and destroy the VM, storage, workspace and job-specific firewall permissions. Retain only sanitized receipts outside the guest.

[Manual dispatch](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#workflow_dispatch) · [Runner networking](https://docs.github.com/en/actions/reference/runners/self-hosted-runners) · [Repository JIT API](https://docs.github.com/en/rest/actions/self-hosted-runners#create-configuration-for-a-just-in-time-runner-for-a-repository) · [GitHub-hosted runners](https://docs.github.com/en/actions/reference/runners/github-hosted-runners)
