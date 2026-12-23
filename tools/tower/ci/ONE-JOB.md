# One disposable Tower job

Use this only for a single manually dispatched synthetic build in an owner-controlled private sandbox. The previously successful hosted run is the reference for the checked-in build scripts, pinned image and expected output. Record its run ID, private repository, branch, actual actor, immutable image reference, fixture tree/checkout and cleanup line before continuing. The new wrapper requires a **new** reviewed workflow commit. It invokes the same verifier and compares both script blobs with the hosted commit before enrollment.

## 1. Prepare one disposable Linux VM

### Tower host tooling

On the Ubuntu Tower, confirm VT-x is enabled and `/dev/kvm` exists. If these tools are already installed, skip the install. Otherwise the host operator runs:

```bash
sudo apt-get update && sudo apt-get install --no-install-recommends \
  qemu-system-x86 qemu-utils cloud-image-utils libvirt-clients libvirt-daemon-system jq libxml2-utils
```

Then verify the KVM device, local QEMU driver and existing virtual networks without starting a guest:

```bash
test -c /dev/kvm && qemu-system-x86_64 --version | head -n 1
sudo virsh -c qemu:///system domcapabilities --virttype kvm >/dev/null
sudo virsh -c qemu:///system net-list --all
```

This is host-side preparation only. Do not grant `wti-ci` membership in host `kvm`, `libvirt` or `sudo`. The host operator controls libvirt, and the guest runner remains a separate non-admin identity. Installing host tooling does not register a GitHub runner or approve use of a default NAT network for the trial.

### Guest and disposable storage

Use a verified read-only guest base and a fresh qcow2 overlay. Put the overlay and all per-run writable guest state in a unique directory directly under a stable, access-controlled parent. Prefer a transient libvirt domain. Record its UUID, local libvirt URI, directory, overlay and a dedicated filtered libvirt network. Keep evidence in a separate private directory on the controller. Use a serial PTY console with logging disabled. Review live XML for unexpected devices, firmware/NVRAM, TPM, snapshots, backing chains, sockets, writable files and host shares. Account for **every** writable path at teardown. Use an unprivileged QEMU process under the normal host confinement policy.

Inside the guest, prepare the administrator-verified runner release, empty runner/work directories and a separate non-admin worker with working user systemd, cgroup v2 delegation, subids, rootless local Podman, jq and Git. Stage the exact hosted-confirmed digest in that worker's store. Use the local engine directly. Keep the worker separate from the live agent and exclude keys, host sockets, credentials, devices and production data. Run the hosted-confirmed `verify.sh --image "$SMOKE_IMAGE"` in this **disposable guest** before registration. Keep the receipt outside the guest and start the runner with an empty workspace. The worker must have sufficient quota for the verifier's two CPUs and two GiB container limit.

Apply firewall and routing policy **outside** the guest. Permit outbound HTTPS only for the documented GitHub runner, logs, checkout, pinned action and release/update endpoints used by this run, plus scoped DNS and time. Verify deny rules for inbound connections and outbound IPv4/IPv6 to host, household LAN, other guests, tailnet, link-local and metadata. No host forwarding, SSH listener, host networking or guest agent channel is necessary. A default NAT network alone generally permits host/LAN access. Retain the effective controller rules and a denied probe to an operator-controlled test endpoint. Do not scan the household network. Keep a host-side inventory of listeners before and after. The build container itself uses `--network=none`.

If KVM is unavailable, **software emulation is a candidate**. Select a separate same-architecture QEMU system VM with libvirt domain type `qemu` (TCG), or QEMU's `-accel tcg` in a separately reviewed configuration. This checker covers local libvirt. TCG translates guest instructions on the host CPU. Boot, Gradle startup and JIT compilation can take substantially longer and consume host CPU throughout. As a trial budget reserve 2 vCPUs, 4 GiB guest RAM and 12 GiB of writable overlay capacity **in addition to** the measured base/image footprint. These are starting allocations, not measured Tower requirements. Confirm host headroom without starving the relay. Time an isolated guest boot and complete offline build before dispatch. Keep the workflow's 15-minute job limit and expire an unclaimed runner after ten minutes. If the measured build leaves insufficient time for checkout and cleanup, defer to hardware acceleration. Do not substitute a container directly on Tower. No firmware change or QEMU installation is part of this candidate.

Controller preflight (Bash, jq, libvirt client, xmllint and GNU coreutils):

```bash
umask 077
check=tools/tower/ci/trial-check.sh
bash "$check" vm-before "$URI" "$VM_UUID" "$TRIAL_DIR" "$OVERLAY" "$NETWORK" > "$PRIVATE_RECEIPTS/vm.json"
```

Check the exit code before using that receipt. The verifier checks the live local domain UUID, disk, interface, selected device exclusions and trial directory. Firewall isolation, signed base contents, storage outside that directory and real resource availability require independent controller evidence.

## 2. Freeze the sandbox and queue exactly once

The private sandbox has no paid branch protection. Use the owner-approved exception only while the owner can account for **every** writer, installed App and administratively eligible runner. Suspend competing automation and agree an exclusive maintenance window. Check repository/org/enterprise runner eligibility, pending jobs and workflow history. A private repo, label, concurrency group or repository variable alone does not authorize a workflow. If the exclusive window cannot be established, stop.

The workflow maintainer reviews and copies only `tower-one-job.yml` to `.github/workflows/tower-one-job.yml` in the approved sandbox. Keep both hosted-confirmed verifier scripts byte-identical there. Review the *whole* workflow, checkout action SHA, diffs and all eligible workflows in the selected commit. Ensure the new manual workflow exists on the default branch and at the selected branch. Existing WtiAdmin workflow rights suffice for workflow maintenance. Owner or existing authorized maintainer sets repository variables `SMOKE_REPOSITORY`, `SMOKE_REF` (full refs/heads ref), `SMOKE_OPERATOR` (exact dispatch actor), `SMOKE_WORKER_LOGIN`, and `SMOKE_IMAGE` (exact digest from hosted evidence). Set temporary `TOWER_ONCE_SHA` to the independently reviewed resulting commit. Use no job secrets, OIDC, cache, artifacts or PR triggers.

Dispatch that workflow once on the reviewed branch with `trusted_sha` equal to the full reviewed SHA. Select the resulting run ID from GitHub and verify the actual actor and parameters. On the owner's **separate workstation**, with a repo-scoped authenticated GitHub CLI, run:

```bash
bash "$check" queue "$REPO" "$BRANCH" "$SHA" "$ACTOR" "$RUN_ID" "$HOSTED_RUN_ID"
```

`BRANCH` is the short branch name. This GET-only check validates repo identity and visibility, current ref tip, workflow path and SHA, actor, attempt 1, hosted proof, matching blobs, sole queued job and repository runner inventory. Inspect hosted logs and both image settings independently. A skipped run or another eligible queued job is a failed preflight. Recheck immediately before JIT creation. These API observations are snapshots; maintain the exclusive window until retirement.

## 3. The owner creates the one-time runner

Only the verified repository owner or delegated repository administrator performs the following enrollment, after both preflights succeed. A fine-grained token for this endpoint requires **Administration: write** on this repository. Use the existing owner context. Do not extend WtiAdmin, copy its credentials to Tower, or use an organization-wide registration. Verify the permitted numeric runner-group ID for the repository; do not guess it. The CLI response contains secret configuration. Use an owner-only RAM-backed directory, disable command tracing and terminal recording, and keep the actual credential in the trusted CLI session.

```bash
set -euo pipefail
set +x
umask 077
name="tower-wti-ci-$RUN_ID"
jit_dir=$(mktemp -d "${XDG_RUNTIME_DIR:?}/tower-jit.XXXXXXXX")
jq -n --arg name "$name" --argjson group "$GROUP_ID" \
  '{name:$name,runner_group_id:$group,labels:[$name],work_folder:"_work"}' |
  gh api --hostname github.com --method POST "repos/$REPO/actions/runners/generate-jitconfig" \
    --input - > "$jit_dir/response.json"
RUNNER_ID=$(jq -er --arg n "$name" 'select(.runner.name==$n and (.encoded_jit_config|length)>0)|.runner.id' "$jit_dir/response.json")
printf 'run=%s runner=%s name=%s\n' "$RUN_ID" "$RUNNER_ID" "$name"
```

Record only the identifiers. If the request times out, inspect repository inventory for the exact name before any retry. If delivery or validation fails, remove the orphan by the verified runner ID. Deliver **only** `.encoded_jit_config` through a private operator-controlled secret handoff to the guest worker (for example an unrecorded local serial console with hidden input and clipboard history/sync disabled). No SSH or inbound network service is required. Avoid displaying the response JSON, logging shell input, or leaving clipboard copies. In the verified runner directory as the worker, with no other users/process monitors or session recorders that can read the transient launch argument:

```bash
set +x
IFS= read -rs -p 'One-time JIT configuration: ' jit
printf '\n'
[[ -n $jit ]] || exit 1
./run.sh --jitconfig "$jit"
runner_status=$?
unset jit
exit "$runner_status"
```

Run once in the foreground, with no service installer. The runner contacts GitHub outbound. Start the ten-minute claim deadline at queue time. The owner monitors the assigned runner ID and name and cancels on a mismatch. Keep the VM isolated through completion.

## 4. Verify the result and destroy the trial

1. Owner checks `bash "$check" outcome "$REPO" "$BRANCH" "$SHA" "$ACTOR" "$RUN_ID" "$RUNNER_ID"`. Accept only a single successful first attempt on that exact runner. Check the log for the reviewed source tree, checkout SHA, pinned image/local ID, Gradle offline success, synthetic result and exact container removal receipt. An exit-zero runner alone does not prove a successful build.
2. On **every** exit, including cancellation and timeout, clear `TOWER_ONCE_SHA`, cancel any unclaimed job, stop its one foreground runner, check repo inventory, and remove the exact orphan ID if still present. The owner then checks `bash "$check" retired "$REPO"`. An API error or ambiguous identity is an incomplete cleanup.
3. The controller destroys the recorded VM/definition and disposable storage. Explicitly account for domain snapshots, saved state, NVRAM, per-run firewall/network exceptions and any private secret handoff outside its overlay. Remove only the identified trial resources, erase the temporary JIT response and clear the clipboard. Compare the before/after listener and firewall inventories. Run `bash "$check" vm-after "$PRIVATE_RECEIPTS/vm.json"` on the same controller and libvirt connection. Retain sanitized IDs, SHAs, guest image digest, elapsed time, PASS lines, empty repo inventory and matched infrastructure teardown evidence. Keep the local machine fingerprint/path receipt private. Missing evidence is a failed or incomplete trial.

[GitHub repository JIT endpoint](https://docs.github.com/en/rest/actions/self-hosted-runners#create-configuration-for-a-just-in-time-runner-for-a-repository) · [JIT isolation and launch](https://docs.github.com/en/actions/reference/security/secure-use#using-just-in-time-runners) · [Runner networking](https://docs.github.com/en/actions/reference/runners/self-hosted-runners) · [QEMU accelerators](https://www.qemu.org/docs/master/system/introduction.html)

### Owner commands for closing the window

Run on the owner workstation. Record the current value before clearing the temporary pin. If ownership or the pin changed during the window, stop for review.

```bash
test "$(gh variable get TOWER_ONCE_SHA --repo "$REPO")" = "$SHA"
gh variable delete TOWER_ONCE_SHA --repo "$REPO"
```

On an unclaimed run, use `gh run cancel "$RUN_ID" --repo "$REPO"` and check the run reached a terminal state. If `retired` still reports a runner, inspect the inventory. Remove an orphan only after the job is terminal and that runner process has stopped. Use the ID saved from the JIT response.

```bash
set -euo pipefail
endpoint="repos/$REPO/actions/runners/$RUNNER_ID"
gh api --hostname github.com --method GET "$endpoint" |
  jq -e --arg id "$RUNNER_ID" --arg name "tower-wti-ci-$RUN_ID" \
    '(.id|tostring)==$id and .name==$name and .busy==false and .status=="offline"' >/dev/null
gh api --hostname github.com --method DELETE "$endpoint"
bash "$check" retired "$REPO"
```

Local regression command: `bash tools/tower/ci/test-trial-check.sh`. It uses real Bash, jq and xmllint with synthetic GitHub responses and a fake libvirt inventory.

## Offline KVM boot proof

From an exact reviewed checkout, on the Tower console, run the helper below. It verifies the Ubuntu LTS guest base against its signed checksum manifest, creates a disposable qcow2 overlay, verifies a paused VM has zero NICs, then boots it. No default network is touched.

```bash
sudo bash tools/tower/ci/tower-offline-boot.sh --preflight
sudo bash tools/tower/ci/tower-offline-boot.sh --boot 2 2048
```

Use the printed private console login; don't paste its password into shared logs. In the guest, run `cloud-init status --wait` and `ls /sys/class/net` (expect only `lo`). Detach the console with Ctrl+] and use the printed exact-UUID stop and cleanup commands. This proves only local KVM boot. Do not register or dispatch a runner until the separate filtered network and disposable guest build preflight pass.
