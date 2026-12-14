# CLAUDE.md

Guidance for Claude Code when working in this repository.

**Standing convention**: anything not verified on real hardware / a real run is explicitly flagged "unverified" — keep doing that.

## ⚠️ MOST IMPORTANT: checklist when adding any new `/srv/<service>` path

Two places must change together. This bug class has cost multiple full VM rebuild cycles.

1. **Make the path exist in the source tree**: a `.gitkeep` under `custom/preseed_iso/srv/<path>/` — `debian.yml`'s wholesale copy ships it inside `day1.deb` automatically. Exception: a genuine **day-0** path must be added to `day0.yml`'s narrow copy-list instead (it only copies `srv/init/`'s three files, never the whole tree).
2. **`custom/preseed_iso/srv/ansible/ansible-navigator.yml`** (`execution-environment.volume-mounts`): add an explicit `src`/`dest` entry. Tasks touching `/srv/<path>` *without* `delegate_to: ansible_runner_host` run inside the EE container, which only sees the host through this list (deliberately not a wholesale `/srv` mount — it must never see `/srv/podman/keys/ansible_runner_ed25519`). Miss it → the task "succeeds" against the EE's throwaway overlay; the failure surfaces much later (missing bind-mount source, exit 125, empty `podman logs`).
3. **The service playbook's `rootless_service_dirs`** (consumed by `rootless_podman_user_setup.yml`): list **both** the new path **and** its parent `_home` dir. Dirs land `root:root 0700` from dpkg; only this list chowns them. Listing only a nested leaf leaves ancestors untraversable → misleading podman permission error (real case: ci-daemon listed only `buildkit-cache`, `/srv/ci-daemon` itself stayed unreachable).

#2 surfaces at build time; #3 only when the service starts — a clean build does **not** prove #3.

## Project status

Ansible builds a Debian 13 (trixie) VM for a standalone ESXi host (no vCenter). DHCP networking. VM `debian-vm`, sudo user `charlie` (SSH-key-only, NOPASSWD sudo).

- **Two-stage build** (see below): day0 = one shared identity-free qcow2 via a real preseed install; Stage 2 clones it and installs `day1.deb` + the VM's identity via a second Packer run — everything done **before** deployment; first real boot only formats extra disks.
- **No vSphere/ESXi API** (`pyvmomi`/`community.vmware` rejected after a chain of real bugs): deliverables are `scp`'d, disks created via `vmkfstools` over SSH. **Registering/powering on the VM stays manual by design.** `.vmx` values are from docs: `guestOS = "debian12-64"` is a guess, `virtualHW.version = "15"` a conservative floor.
- **SSH host key is pre-generated** (`custom/generated/keys/<vm_name>_host_ed25519`) and installed at build time — fingerprint known before boot; shipped as files, never inlined in `sh -c`.
- Gotcha: `ansible.builtin.command`'s cwd is the playbook file's directory — relative paths in `command:` tasks must be absolute.

## Directory layout

- **Repo root** — official Ansible skeleton; `roles/`/`group_vars/`/`host_vars/` empty/reserved (project never used real roles — all includes are explicit-path). `playbook/` grouped by WireGuard side: `control-panel/debian/` (`day0.yml`, `debian.yml`), `wsl/` (`network.yml`, `sync-range.yml`, `connect.yml`), `windows/` (`add-peer.yml`), `range/` (deploy/stop).
- **`custom/`** — everything else: `iso/` (+`manifest.json`), `generated/` (output + keys), `scripts/` (`tasks/go-task/` = Taskfile namespaces; `tasks/ansible/` = task fragments), `template/`, `preseed_iso/`, `range/`, `day0/packer/`, `day1/` (deb + packer), `.env`/`.env.example`.
- **`custom/preseed_iso/`** mirrors the VM's filesystem: `srv/` → `/srv` (day-1 except `srv/init/`), `bootstrap/` → `~{{ vm_user }}/bootstrap/`, `usr/local/bin/`, `etc/`. `template/` holds the two rendered deliverables: `day0-preseed.cfg.j2` (only preseed file left) and `debian.vmx.j2`.
- **`custom/range/`** — local dev range, QEMU directly on WSL2 (the old Vagrant/Hyper-V layer is deleted; `task range:sync` is the fast-iteration tool). `range:build` = same `debian.yml` with `is_dev=true` → qcow2 + `.meta.json`; `range:deploy` boots a COW overlay with `qemu-system-x86_64 -daemonize`; pidfiles under `custom/range/generated/run/<vm_name>/`.

## Two-stage build: day0/day1

User requirement: day-1 content must be **fully installed before the real VM's first boot completes** (ruled out cloud-init designs; cloud-init stays installed, `NoCloud`-pinned, as a safety net only).

**Boundary (user-stated)**: day-0 = base infra + CLI tools via apt/curl, not podman-managed (firewall, SSH, WireGuard, podman + networks, `software-install.sh` tools, squid). Day-1 = the 10 podman services (harbor, caddy-proxy, openbao, forgejo, rustfs, ci-daemon, prometheus, perses, otel-collector, dex) + everything serving them (rootless accounts, almost all of `/srv/`, caddy sites, `bootstrap-sudo`/`bootstrap-services`). Day-2 out of scope.

**Stage 1 — `task day0:build` (`day0.yml`)**: real preseed/d-i install via Packer `qemu` builder, fully local. Output: shared `custom/generated/day0/debian/disk.qcow2` (OS, `var/preseed-packages.yaml` packages, `charlie`/`ansible-runner` accounts + empty `podman-svc` group, WireGuard units present-but-disabled). No per-VM data; Packer's `builder_public_key` is wiped by `shutdown_command`. Rerun only when the package list changes (`task day0:status`). **A `var/preseed-packages.yaml` addition does nothing until day0 is rebuilt.**

**Stage 2 — `task build:debian` / `task range:build` (`debian.yml`)**:
1. `qemu-img create -b` COW clone (never mutate day0's image).
2. `virt-customize --ssh-inject charlie:file:<temp-pubkey>` — offline injection of a build-only key (the shared image has no authorized_keys).
3. Build `day1.deb` (`fakeroot dpkg-deb --build` — without fakeroot the control node's UID becomes file owner) from a staging tree mirroring `srv/` (minus `init/`) + compiled bootstrap binaries, `nas-clone`, rendered vars/caddy sites, and (when `is_basic_host`) the Harbor offline installer tgz. `postinst` only does what packaging can't: `useradd` service accounts, chown by name, run `firewall-day1.sh`, create wg-conf symlinks.
4. Second Packer run (`disk_image = true`, boots the disk, no ISO): file provisioners push `day1.deb`, host keypair, WireGuard confs, and a re-rendered `firewall-day0.sh` with the real `is_basic_host`/`is_dev`; shell provisioner installs the deb, sets hostname, appends chrony's exact `allow <chosen wg-cluster subnet>` (day0 writes no allow at all — the subnet is a per-VM form answer day0 can't know), swaps real authorized_keys, enables WireGuard, restarts `firewall-day0.service`.
5. Production: convert to vmdk + `vmkfstools -i` upload. Range: Packer output already is the final qcow2.

- **Only thing not doable at build time**: extra disks don't exist yet — `format-extra-disks.sh`/`.service` runs on the real first boot, gated `ConditionPathExists=!/srv/done/extra-disks.done`.
- **Firewall split**: `firewall-day0.sh.j2` (WireGuard/SSH/NTP/squid, `ufw default deny`+enable) vs `firewall-day1.sh.j2` (everything referencing day-1 service ports; only adds rules + reload). `day0.yml` never loads day-1 `var/*.yaml`.
- **`var/global/`**: files with multiple consumers — `wireguard.yaml`, `k3s-ingress.yaml`, `service-aliases.yaml`; land at `/srv/ansible/var/global/`. `wireguard.yaml`/`var/k3s.yaml` are `template`d (contain `is_dev`-driven Jinja), `service-aliases.yaml` plain-copied.
- **Unverified**: `virt-customize --ssh-inject` on this layout; `disk_image = true` behavior; Packer `-var` quoting of authorized_keys.

## Range networking: QEMU user-mode (passt)

`range:deploy` connects QEMU to a sidecar `passt` over a UNIX-socket `-netdev stream`. `passt` binds forwarded ports scoped to `127.0.0.1` (`-t 127.0.0.1/52222`, `-u 127.0.0.1/51820`, +`51821` when `is_basic_host`) — deliberately not wildcard, so under WSL2 **mirrored networking (hard dependency)** only native Windows reaches them via shared loopback, never the LAN. Everything else rides the WireGuard tunnel.

**Why passt, not SLIRP** (found via real tcpdump): SLIRP forwards host-loopback connections with source `127.0.0.1`; the guest drops that on `ens3` as a **martian packet** — before ufw, unfixable by firewall rules. That's what broke Windows's WireGuard handshake to a `127.0.0.1` Endpoint. `passt` remaps loopback sources to the gateway. Launched `-a 10.0.2.15 -n 24 -g 10.0.2.2` (same constants as SLIRP's defaults, so `range_qemu_gateway` consumers needed no value change). `day0:build`'s Packer install still uses SLIRP (its traffic never crosses the boundary). The old Hyper-V VMSwitch workaround is deleted (never worked, wrong layer); `range.yaml`'s `vm_endpoint_ip` is `127.0.0.1`.

`range:deploy` always kills any running passt/QEMU pair first (pidfiles + a name-based `pgrep -f 'qemu-system-x86_64 -name range-'` sweep for orphans) — "destroy and up". Only one range VM at a time.

**Unverified**: passt's remap fixing the Windows handshake end-to-end.

## Commands

- `task --list`; `task install` (local tooling); `task install:day0-tools` (packer/qemu/libguestfs)
- `task select-iso` / `verify-iso` — pick/verify an OS from `custom/iso/manifest.json`
- `task day0:build` / `day0:status`
- `task build:debian` — Stage 2 for production; sources `custom/.env`; does **not** register/power on (final debug says what to do, incl. the `known_hosts` line); fails fast without day0. Never touches peer-joining (`task add-peer`'s job, strictly run-time).
- `task range:build` / `range:deploy` / `range:sync` / `range:add-peer` / `ssh:range`

## Architecture

### Build tooling

- `Taskfile.yaml` includes namespace files from `custom/scripts/tasks/go-task/`.
- `custom/iso/manifest.json` — OS → `{"iso-path", "build-path"}`, single source of truth. `verify-iso/debian.sh` verified against Debian 13.7.0.
- `remaster-iso/debian.sh` — injects files + patches BIOS/UEFI boot menus (only the first `grub.cfg` menuentry; isolinux `timeout 0` = wait forever). Only `day0.yml` calls it.
- `custom/generated/`: `preseed/<vm>/`, `iso/<vm>/` (deliverables), `day0/debian/` (shared), `stage2/<vm>/` (scratch, deleted on success).
- `debian.yml` runs against `localhost`; constants in `var/*.yaml` (YAML so constants can carry comments). Hardware profiles: `var/hardware/debian-{dev,production}.yml`. All service image refs centralized in `var/images.yaml`.
- `custom/.env` = hypervisor secrets + genuinely external credentials. **Never read a filled-in `.env`.** Hypervisor SSH uses `sshpass -e` (accepted /proc tradeoff).

### Day-0 first-boot scripts (`srv/init/`)

Chain: `podman-network.sh` → `firewall-day0.sh` → `software-install.sh`. day0's `shutdown_command` disables the first and last (never re-run on a clone), leaves `firewall-day0` enabled — it deliberately has **no** `ConditionPathExists` guard so Stage 2's overwrite+restart takes effect. `finalizer.sh` unused (would delete `firewall-day0.sh`). `firewall-day1.sh.j2` lives here but is day-1.

- `podman-network.sh` — creates the named networks (`ee-build-network`: EE image builds, WireGuard-unreachable; `ansible-builder-network` `10.90.0.0/24` gw `10.90.0.1`: EE runtime). Gotcha: netavark doesn't plumb the gateway IP until a container attaches — never bind a service to it; use ufw dest-match + source ACLs.
- `software-install.sh` — installs `task`/`gum`/`yq`(mikefarah)/`rc`/`helm`/`helmfile`/`ansible-navigator` into `/usr/local/bin`. Rootless; only final placement uses `+`-prefixed privileged `ExecStart=`. Staging is `CacheDirectory=` (disk-backed) — switched from `RuntimeDirectory=` after helm+helmfile blew past the build VM's ~196M `/run` tmpfs (presented as a "stuck" day0:build: the oneshot failed mid-`tar`, Packer's done-file poll waited forever). Downloads use `--retry 10 --retry-delay 3 --retry-all-errors` (`After=network.target` ≠ DNS ready). VM uses network-manager.

### squid (TLS-bump forward proxy)

`bootstrap/services/squid.sh`: `squid-openssl` (plain squid can't ssl-bump), full TLS bump so the whitelist (`/etc/squid/allowed_domains.txt`) checks the real Host, not spoofable SNI. Host podman/skopeo trust the CA too, so the EE base-image pull is whitelist-audited. Lessons:
- The self-signed CA needs `-addext` for `keyUsage`, `subjectKeyIdentifier`, `authorityKeyIdentifier` — OpenSSL adds none automatically; strict validators reject without them (two real bugs). The idempotency guard means CA fixes only reach newly provisioned VMs.
- **A blocked CONNECT surfaces to clients as a TLS error indistinguishable from CA bugs — check `access.log` for `TCP_DENIED` before assuming a CA regression.** Real case: ansible-galaxy tarballs 302-redirect to `ansible-galaxy-ng.s3.dualstack.us-east-1.amazonaws.com`; whitelist the exact hostname, never `.amazonaws.com`.

### EE container / ansible-navigator / ansible-runner model

- EE image: hand-written `srv/ansible/Containerfile`, `FROM debian:13-slim`, plain `podman build` (`ansible-builder` is RHEL-only; Fedora PAM broke against the Debian `/etc` mount). Proxies via `--build-arg` only. `kubernetes.core:7.0.0` pinned, installed to `/usr/share/ansible/collections`.
- `ansible-navigator.yml` `container-options`: `--user=0` (genuine root — apply.sh chain is root-invoked; without it `become_user` silently runs as the wrong host account) and `--interactive=false` (ansible-runner always appends `--interactive`; interactive stdin never EOFs → hang after the playbook finishes — bit twice). No `--privileged`. Image PAM lacks `pam_rootok.so` → narrow `/etc/sudoers.d/ansible-ee-rootless-become`.
- **Delegation model**: every `podman`/`podman-compose`/`systemctl --user` task as a service user carries `delegate_to: ansible_runner_host` (`inventory/ansible_runner.ini`, `ansible_host=10.90.0.1`). Identity: `ansible-runner`, sudoers `ALL=(%podman-svc) NOPASSWD: ALL` (rootless podman is UID-keyed). Service users keep `nologin`. Auth: ed25519 key fed per-run via `podman secret create`/`rm` in a `trap EXIT`.
- `sshd` uses **`ssh.socket` + `FreeBind=true`** — the gateway address doesn't exist until a container attaches, so a boot-time `ListenAddress` bind fails. FreeBind keeps "WireGuard down ⇒ unreachable" intact.
- EE mounts are narrow: `/etc/ssl/certs`, ro `/etc/passwd`/`group` (NSS for `enable-linger`), explicit `/srv` subdirs, `/etc/credstore`, and `/run` as raw `-v /run:/run:rw,rslave` in `container-options` (structured list rejects `rslave`; without it a post-start `/run/user/<uid>` is invisible).
- Confirmed fixes: rootless users need `cgroup_manager = "cgroupfs"`; `uidmap` is separate from `podman`; health-check with `podman ps` (`podman info` fails without a PAM session); `TMPDIR` must be host-backed; apt's `yq` is kislyuk — project needs mikefarah (Containerfile **and** host); `command -v` isn't exec'able — use `which`; ansible-runner auto-mounts only the dirname of the literal playbook path → playbooks in subdirs need explicit mounts of shared fragments; `useradd -m` doesn't chown an existing home; `acl` package required for delegated `become`; `passt`/`slirp4netns`/`nftables`/`aardvark-dns` must be explicit under `--no-install-recommends`.
- **Cross-rootless-user loopback access = `pasta -T <port>`, project-wide** (replaced all `allow_host_loopback`/`--map-gw` gateway schemes and the interim `caddy-services-network` fixed-IP design). `-T` forwards only container→host-loopback to that one port. Consumers list exactly what they need: caddy-proxy 7 (its backends), Perses 1 (prometheus), Prometheus 3 (node-exporter, otel exporter, bucket-exporter), RustFS 1 (OTLP push, outbound only — deliberately zero inbound capability), bucket-exporter 1 (rustfs S3). All `*.caddy.j2` `reverse_proxy` targets are plain `127.0.0.1:<port>`. No container-name DNS under pasta — node-exporter publishes to loopback like everything else. Compose gotcha: adding any named network disables the implicit default network project-wide — re-declare `default: {}` explicitly. Unverified: `-T` end-to-end.

### Install chain (`apply.sh` / bootstrap-services)

Order: **harbor → caddy-proxy → openbao → forgejo → rustfs → ci-daemon → prometheus → perses → otel-collector → dex → activate-services**. OpenBao must follow Harbor yet precede Forgejo/RustFS (they fetch credentials live). Each `bootstrap/services/<svc>.sh` wrapper is skip-if-done via its playbook file's existence (playbooks self-delete on success — except `harbor-secret-encode.yml`, `k3s-install.yml`, and `activate-services.yml`). `apply.sh` is designed to rerun from scratch; no mid-playbook resume guards.

- **Activation layer (2026-12-14)**: `activate-services.yml` is apply.sh's unconditional last step (no skip guard — that *is* the never-missed guarantee: any successful apply.sh run ends with it). The last-5 services (ci-daemon/prometheus/perses/otel-collector/dex — nothing in the chain consumes them at install time) only lay down files; their start + health waits and **the chain's single caddy-proxy restart** (was 4 per-playbook restarts; sites.d read only at startup) happen there. Loop source is **podman-svc ∩ linger** (postinst adds every service user to podman-svc; sudoers is already `%podman-svc`-keyed; ansible-runner filtered out by linger), units = Wants of default.target+timers.target after daemon-reload ("make live state = post-reboot state"; unverified for Quadlet-generated wants). Can't defer: harbor (everything pulls through it), caddy first start, openbao (live credentials), forgejo (in-playbook `podman exec` admin create — its health check is now loopback `127.0.0.1:3100`, no longer through caddy), rustfs (otel's `rc` needs its live admin API). E2E checks through caddy use the fixed `*.svc.internal` aliases (never form hostnames — the playbook never self-deletes and must not depend on form values).
- **Each `*_runtime_vars.yml.j2` must re-declare every value its VM-side playbook needs** — build-time `var/*.yaml` values don't reach the VM automatically (real bug: `openbao_home` undefined).
- Loopback health checks always need `delegate_to: ansible_runner_host` — the EE's loopback is not the host's.

### Harbor

- Local-vs-external is the build-time `is_basic_host` form question (`custom/scripts/vm-form/debian/main.go`). `true` → `debian.yml` downloads + checksums the offline installer and bakes it in (delete-then-conditional-recopy so a stale tgz can't leak into a later `false` build); `bootstrap-services` just checks whether `/srv/harbor/offline-installer/` exists.
- `harbor.sh` writes `/srv/harbor/registry-location` (k3s reads it) and installs the CA into the system trust store.
- Robot API returns the full `robot$<name>` — don't prepend again. Compose is `yq`-patched; loopback API checks go through `delegate_to`.

### caddy-proxy / ingress

- Ports: 8443 (TLS) + 8080 (plain HTTP → `force-https.caddy`, host-less `:8080` `redir https://{host}{uri} permanent`; host-less non-standard ports get no auto-TLS). Never NAT 80 to the TLS port — two protocols can't share a socket.
- NAT: PREROUTING REDIRECT 443→8443 / 80→8080, `-i wg-*` for WireGuard, `-s {{ lan_subnet }}` for LAN. Hairpin (VM self-connect via its wg address) needs **OUTPUT + DNAT to the real address** — OUTPUT+REDIRECT rewrites to 127.0.0.1 where nothing listens (real bug).
- `podman -p` binds wildcard (DHCP LAN IP unknowable at render time); access control lives entirely in the firewall. Web services are LAN-reachable; SSH stays WireGuard-only.
- Dedicated cluster-subnet-only ports: 8444 (`h2c://` → buildkitd gRPC) and 8445 (whole OpenBao API). These sites render at **build time** in `debian.yml` (all values known — don't hardcode literals in non-templated files); hostname-routed sites (harbor/forgejo/rustfs/perses/dex) render at VM runtime from form answers.
- **Deliberate gap**: no DNS for `*.internal` — every client adds its own hosts entry; `dns-apply.sh` only writes the VM's own `/etc/hosts`, and its `prefer-basic` flag is opt-in per call (only `harbor_hostname` passes it — `10.104.0.0/24` is Harbor-only).
- **Service aliases**: the 5 Host-routed services each have a fixed `<service>.svc.internal` alias (`var/global/service-aliases.yaml`, hardcoded, not operator-editable) as a second site address — operator hostnames are mutable form answers, never permanent identifiers (k3s depends on the aliases).

### Forgejo (mandatory)

- Compose project with sibling `forgejo-db` (Postgres); data in podman **named volumes** (`var/volumes.yaml`; standing preference: no bind-mounting bulk data). `DISABLE_SSH: "true"` (Caddy can't proxy raw SSH; deferred).
- `SECRET_KEY`/`forgejo_db_password`: podman secrets generated in-memory per run (`lookup('password','/dev/null')` → `podman secret create`, existence-gated) — rotation invalidating sessions is desired behavior. `task decode:forgejo` reads them back. Deliberately not in OpenBao (single internal consumer).
- Admin created via `forgejo admin user create` (flags/idempotency string read from source).

### RustFS + disks + backups

- RustFS: one container, oneshot `systemd --user` unit; S3 9000 + console 9001, loopback-only; console behind caddy, S3 API unexposed. Root credentials owned by OpenBao (`secret/rustfs/root`), fetched live.
- **Disks are data, not code**: `vm_extra_disks` in the hardware profiles (`{name, size_gb, partitions: [{mount_path, owner?, bucket_names?}]}`); one generic loop each in `debian.yml` (vmkfstools), `debian.vmx.j2` (`scsi0:N`), and the format script. Adding a disk = data-only change. A bucket entry's `owner` means **extra writer granted via `setfacl` (+default ACLs)**, never directory ownership — bucket dirs always belong to the partition owner (rustfs), because the RustFS server's real host identity is `rustfs` (keep-id) and chowning a bucket to the writer (the old design) made RustFS itself unable to list it: S3 returned AccessDenied even to the root key (real failure 2026-12-14 — auth passed, the filesystem layer below denied).
- RustFS disk: storage (`/var/lib/rustfs`) + endpoint (`/var/backups/rustfs`) partitions; `use_nas=true` drops the endpoint partition (storage gets 100%) via `effective_partitions`, consistently across all sub-loops.
- Buckets = first-level folders pre-created under the storage root; names come verbatim from Forgejo's `volumes.yaml`.
- **Backups**: `forgejo-volume-sync.service`/`.timer` (03:00, root unit) → `OnSuccess=` → `rclone-backup.service` (chained, never racing timers). Bucket dirs = podman volume names, verbatim — both are the **kebab-case** `forgejo-data`/`forgejo-db-data`: S3 bucket naming forbids underscores (real failure: RustFS console rejected `forgejo_data` with "The specified bucket is not valid"), and the user's call was to rename the volumes themselves at the source (`forgejo/var/volumes.yaml`; compose pins names via explicit `name:` so the rename flows everywhere) rather than keep underscore volumes and `replace('_','-')` at the bucket side — one name, one spelling. `forgejo-data` = rsync from `podman volume inspect --format '{{.Mountpoint}}'` (never assume the path); `forgejo_db_data` = `pg_dump -Fc` via `podman exec` (**never raw-copy live PGDATA**). Root → rootless podman via `su -s /bin/sh forgejo -c "XDG_RUNTIME_DIR=/run/user/$(id -u forgejo) podman ..."`. Unverified: pg_dump's no-password socket assumption.
- **No rclone.conf exists.** `use_nas=true` → `ExecStart` runs `/usr/local/bin/nas-clone` (rendered only when `use_nas`): every invocation reads `secret/nas/rclone` from OpenBao fresh, `rclone obscure`s the password, execs real rclone with connection-string syntax — rotation takes effect next run, nothing touches disk. `use_nas=false` → plain path-to-path sync (build-time `{% if %}` fork). Works because rclone holds no persistent identity; services that load credentials at startup need explicit change-password handoffs instead.
- `/srv/scripts/` conventions: `await/` (poll a unit), `jobs/<domain>/` (trigger a oneshot on demand), `openbao/` (all OpenBao tooling in one domain folder: `encode/`, `decode/`, `show-ci-token.sh`, `k3s/` — postinst chowns the whole folder to `openbao`).

### ci-daemon

Rootless `moby/buildkit:v0.32.2-rootless`. **No bearer token/auth daemon (user-rejected)** — `wg-cluster` (form-chosen subnet) membership *is* the boundary; TLS terminates at caddy 8444. Fetches `harbor/local-robot` + `mirror-puller` into two single-JSON podman secrets (`harbor_push_credential`/`harbor_pull_credential` — a credential pair is one secret, never split, never a plaintext file). Buildkitd doesn't mount them yet. Unverified: the rootless seccomp/apparmor/fuse flags under podman; Caddy h2c→gRPC end-to-end.

### OpenBao + credential model

Single home for infra credentials. **No secret touches disk except `/srv/openbao/secrets/init.json`** (`root:root 0600`, `-secret-shares=1`, single-operator homelab); everything else lives in OpenBao or one process's memory. Non-delegated EE tasks are genuine root, which makes the 0600 writes safe.

- **`/srv/scripts/openbao/encode/openbao.sh <category>/<key> field=value_or_generate`** — generic, idempotent (returns existing value; generates only on first call). Consuming services call it themselves (`delegate_to` + literal `sudo`; grant `ansible-runner ALL=(root) NOPASSWD:` keyed to that exact path). `openbao-install.yml` knows nothing about other services' credentials. Talks to `127.0.0.1:8200` with curl+jq — callers never touch `/srv/openbao`.
- **`openbao/decode/openbao.sh`** — operator-facing, sudo-gated, `gum choose` + curl/jq; `openbao/decode/openbao-cli.sh` is the non-interactive pure-read variant for playbooks. No `bao` CLI, no `community.hashi_vault` anywhere.
- **Harbor chicken-and-egg (file-free)**: only the admin password needs a bootstrap temp value — held in `apply.sh`'s shell memory, passed via `--extra-vars`; post-openbao, **`harbor-secret-encode.yml`** generates the real value (`secret/harbor/admin`) and rotates Harbor live. Robots created post-openbao with OpenBao-generated secrets: push robot → `secret/harbor/local-robot` (fixed account `ci-daemon-push`); pull robot → `secret/harbor/mirror-puller`, named `<project>-mirror-puller` (**per-VM** — system-robot names are Harbor-global on a shared external Harbor; delete-and-recreate must only hit this VM's own). External branch: admin env credentials are memory-only passes, **never archived into OpenBao** (root-grade; pull-only consumers get the robot). The playbook doesn't self-delete (idempotence = KV-existence guard; it's the manual-rotation entry point); its final step unconditionally rewrites `/etc/credstore/harbor-mirror-auth.json` (containers-auth.json format, root 600) to the pull robot. `apply.sh` passes memory values as one `jq -n` JSON in a single `--extra-vars` (safe quoting; argv visibility = accepted tradeoff). Credential logic lives in this playbook — not apply.sh shell, not service playbooks (`k3s-install.yml` is the sole exception).
- **All images pull through Harbor's proxy cache.** Rootless `podman pull` against a private mirror project gets 401 and **silently falls back to upstream** — the canonical silent-fallback bug here. Mechanism: `pull_and_save_via_harbor()` (`systemd-run --uid=ansible-runner --property=LoadCredential=...`) streams the image straight to `/srv/podman-svc/images/<svc>.tar` via a single `skopeo copy docker://… docker-archive:<tar>:<ref>` (2026-12-14, replacing the old podman pull/save/rmi triple — no intermediate containers-storage copy, ~half the transient disk, no leftovers on interrupt, and the layer-extraction lchown failure class that originally forced ansible-runner's subuid allocation can't occur on this path); playbooks `podman load` — service users never see a registry. caddy's own image: `harbor_pull_caddy_image()` pulls directly from Harbor between the harbor/caddy steps — on the local branch this **cannot** be a plain `podman pull --tls-verify=false` against the loopback plaintext port (real failure: Harbor's token-auth realm scheme is pinned to https by `external_url` while the host follows the request, so the client dials https on an http-only port → "server gave HTTP response to HTTPS client"); instead it fetches the bearer token itself over plain HTTP (basic auth, admin bootstrap password) and feeds it to `skopeo copy --src-registry-token` straight into a `docker-archive:<path>:<ref>` tar — skopeo is the only tool in this stack that accepts a raw registry token, hence its addition to the day0 package list. Locally-built images: `build_and_save_via_harbor()` builds as root with `REGISTRY_AUTH_FILE` (same storage for pull+build sidesteps digest preservation). Genuine exceptions: Harbor itself (offline installer) and the EE base image (via squid). `ansible-runner`'s subuid/subgid allocation is kept (harmless, and other podman uses may still need it) even though the skopeo pull path no longer extracts layers.
- `.env` keeps only genuinely external credentials (`docker_account`/`docker_pat`; NAS creds when `use_nas`) — OpenBao archives copies. Internal single-consumer passwords (harbor/forgejo DB) are generated inline — "rotatable later" and "human must pick it" are different questions.
- **k3s → OpenBao**: caddy 8445 (cluster subnet only) + `openbao/show-ci-token.sh` (renamed 2026-12-14 from `jobs/openbao/issue-k3s-token.sh` — the old name was too easy to confuse with the k3s **cluster** token; this one is the OpenBao access token for k3s-side CI) — idempotent read-only policy (`k3s-ci-reader`, scoped to `secret/data/harbor/local-robot`), mints a **fresh token every run**, printed once for manual paste into k3s (manual boundary for external systems). Kubernetes auth method deliberately deferred. Unverified: `ttl=8760h` vs default `max_lease_ttl` clamping (script prints real `lease_duration`).

### Prometheus + Perses (host monitoring only)

- Quadlet units, no compose. `prometheus` user: prometheus + node-exporter; `perses` user: Perses with **file-based provisioning**, resources written by `perses-install.yml` at runtime (convention: even build-time-known service config is written by the install playbook, not pre-rendered). Dashboards ported from the k3s chart minus node-pinning; `harbor.yaml` written only `when: install_harbor | bool` (extra-var from apply.sh's `INSTALL_HARBOR` — the real "is Harbor here" answer, distinct from `is_basic_host`).
- Prometheus has no caddy site/hostname (only Perses reads it). Writable mounts use `:U`; Perses's image UID unverified.

### otel-collector + rustfs-bucket-exporter

- One rootless user, two Quadlet containers: otel-collector receives RustFS's OTLP push (`RUSTFS_OBS_ENDPOINT`) → Prometheus format; bucket-exporter polls the MinIO-wire-compatible admin API for bucket/object counts.
- bucket-exporter source is a **byte-for-byte vendored copy** of `/var/projects/lg-laravel/services/rustfs-bucket-exporter` — keep unmodified. Built locally via `build_and_save_via_harbor`.
- Auth: `metrics-reader` RustFS admin user (fixed access key; secret in OpenBao), created via the `rc` CLI. Unverified: `rc` syntax, `RUSTFS_OBS_ENDPOINT`, otel-contrib config path.

### Dex (pre-deployed for a future Argo Workflows UI)

`dexidp/dex` OIDC IdP, static passwords, rootless `dex` user, hostname-routed (`dex_hostname` form question — required regardless of consumers: the OIDC `issuer` must exist first), port 5556. Credentials via `encode.sh dex/argo-workflow`; bcrypt hash computed by `dex-install.yml` via `htpasswd -nbBC 10` (`apache2-utils` is **day-0** — needs a day0 rebuild). `redirectURIs[0]` is the literal `"PLACEHOLDER"`, hand-edited when a real Argo Workflows exists — never invent a callback URL for a nonexistent client.

### k3s (not a podman service)

`k3s-install.yml` (via `bootstrap/k3s-install.sh` — operator-run, independent of the apply.sh chain) installs k3s as a root systemd service: **this VM is the control plane**; agents join over WireGuard. Idempotency = live `kubectl get nodes`, not a sentinel file.

- `cluster_token` via `/srv/scripts/openbao/k3s/generate-token.sh` (wraps `encode`; reruns return the same value — agents need it). The `k3s/cluster-token` KV path is defined once in `openbao/k3s/config.sh`; siblings `rotate-token.sh` (force-new value; k3s config must be re-applied afterwards) and `show-token.sh` (pure read) share it.
- `registries.yaml`: `docker.io` mirror from `/srv/harbor/registry-location` + `configs.<registry>.auth` with mirror-puller fetched live (containerd has its own config format; only docker.io wired so far). TLS trust already handled (CA in system store; Go falls back to the system pool).
- The playbook pre-creates the nine namespaces the operator layers use (so their manual Secrets can be created before the first apply), runs `helmfile apply -f network.yaml.gotmpl` itself (Cilium + node-local-dns — no CNI until Cilium; `disable-kube-proxy`+`flannel-backend=none`), and runs the BPF-route-ready/coredns race check inline, not as a Helmfile hook (helm `--wait` only proves the agent is healthy, not that the kubernetes Service is in the BPF LB map). `basic`/`monitor`/`ci`/`workflow` stay operator-run against `helmfile.yaml`.
- **Use `kubernetes.core` modules, never `kubectl` + shell** (explicit user direction). Rollout checks re-implement `kubectl rollout status`'s real algorithm (`until` on observedGeneration/replicas/updated/available) — `wait_condition` is an early-returning approximation. Requires `python3-kubernetes` as a **day-0 package** (modules execute on the delegate host, not the EE).
- **Helmfile v1 (v1.8.7 pinned) only templates `.gotmpl`/`.tmpl` files** — plain `.yaml` is read verbatim, `{{ }}` included (opposite of v0.x). Files containing `{{ }}` carry the `.gotmpl` suffix. `HELMFILE_RENDER_YAML=true` rejected (easy to forget, silent failure).
- Cilium values via Helmfile `environments:` (`-e stage`/`-e production`), decided at build time by `var/k3s.yaml`'s `k3s_helmfile_environment` (`is_dev`-driven). Base `cilium.yaml` (`ipam.mode: cluster-pool` — `cluster` is invalid); `-stage` empty (452Mi range VM may not fit the stack — unverified); `-production` carries the reference's verified resources.
- **Template-render comment trap**: Ansible `template` and Helmfile's Go-template pass evaluate `{{ }}` even inside `#` comments — describe double-brace syntax in prose, never literally (a comment once crashed the render).
- node-local-dns: custom Corefile via `values/network/dns.tpl` + Helmfile `readFile` (returned text is inserted literally, not re-scanned — defers chart-level `{{ .Values.x }}` to Helm's `tpl()`; `readFile` paths resolve relative to the `-f` file's directory). It answers the five `*.svc.internal` aliases with `wgClusterVmAddress` via a `hosts` plugin (pods can't see the VM's `/etc/hosts`). Aliases are forwarded from `var/global/service-aliases.yaml` through `k3s-install.yml`'s `--state-values-set` (single source of truth — the playbook *is* the Ansible↔Helmfile bridge). `ci.yaml.gotmpl`'s argo-workflows SSO issuer = literal `"https://dex.svc.internal"`.
- Unverified: no `helmfile apply` has completed against this tree; `kubernetes.core` modules under this delegation setup; `.Environment.Name` resolution when invoking `network.yaml.gotmpl` standalone.

## WireGuard (mandatory, not optional)

Every build is a WireGuard server (an `enable_wireguard` toggle was rejected). Peers enroll strictly at run-time via `task add-peer` / `range:add-peer`. WSL2 and native Windows are independent stacks and need **separate identities** (sharing one hits WireGuard's peer-roaming conflict).

- **The wg-cluster subnet is a per-build form answer, not a project constant** (`vm-form`'s `wireguard_cluster_cidr` question): any /24 inside 10.0.0.0/8, validated in the form (format, host-bits-zero, no overlap with reserved subnets: wg-basic 10.104.0.0/24, podman nets 10.90/10.80.0.0/24, passt 10.0.2.0/24, k3s 10.42/10.43.0.0/16) and re-asserted by `debian.yml`. Convention (defaults in `var/global/wireguard.yaml`, used only form-less): production 10.106.0.0/24, range 10.105.0.0/24 — **must differ**, both share WSL2's known_hosts/wg0.conf (real collision seen). Derivations: VM = `.1`, WSL2 = `.2`, Windows default = `.3`. `debian.yml` persists the choice to `<keys_dir>/wireguard-keys/<vm_name>_wireguard_cluster_subnet` — the **only** runtime source: `task add-peer`/`range:add-peer`/`connect.yml` derive addresses from it; `task ssh` parses the VM address back out of `known_hosts`; VM-side `srv/network/cluster/add-peer.sh` derives its prefix from the conf's own `Address` line. The "/8 constraint" exists because the one genuinely build-independent pre-written rule (`playbook/wsl/network/network.yml`'s Windows firewall `wgx_subnet`) can only pre-allow the whole /8; anything that *can* wait until the subnet is known writes the exact value instead — chrony's `allow` is written by Stage 2's shell provisioner (day0 writes none; chrony serves no clients by default).
- **`playbook/wsl/connect.yml`** — production-only. Uses the one fixed build-time bootstrap identity (`wsl_peer.yml`, subnet's `.2` — production sshd only listens on the WireGuard address, so something must make the first connection), brings up wg0, waits for a handshake, writes the persistent `known_hosts` entry. Idempotent. `wsl_peer.yml`'s keys are `creates:`-guarded (immutable identity) but the address file is force-overwritten each build to track the chosen subnet — one active tunnel at a time is the standing wg0.conf assumption; to reconnect to an older VM built on a different subnet, re-run its build.
- **`playbook/windows/add-peer.yml`** — knows nothing about `is_dev`; parameters: `keys_dir`/`driving_ssh_target`/`driving_known_hosts_path`/`wireguard_cluster_vm_address` (all derived by the calling task from the persisted subnet file). Generates a brand-new identity purely in Ansible facts (`no_log`, never a file), `wg set`s it onto the live interface (lost on reboot — re-run), writes Windows's `.conf`. Address asked interactively (default = subnet's `.3`); a stale peer at it is removed first. Production: `connect.yml` then this over the tunnel; range: skip connect.yml, use `vm_endpoint_ip` + `/dev/null` known_hosts. Byte-identical Ansible both ways — differences live in the Taskfile layer.
- Key fragments: `custom/scripts/tasks/ansible/wireguard_keys/` (`vm_key.yml` build-time only; `wsl_peer.yml` the one bootstrap identity). Templates: `wireguard_control_panel/wg-cluster.conf.j2` (server = subnet's `.1`/24; Windows's dynamic peer never appears in it), `wireguard_agent/wg0.conf.j2` (shared client template, rendered per identity).
- WireGuard unit definitions are baked into day-0 but **not enabled there** — Stage 2 writes the real `.conf` first, then enables (no window with a missing/stale conf).
- **`is_dev`** (range only): additively relaxes `authorized_keys` `from=` + day-0 ufw rules to `lan_subnet` + `range_qemu_gateway`. **`is_basic_host`**: `true` = this VM *is* `10.104.0.1/32` at build time; `false` = joins `wg-basic` later via `/srv/network/basic/join.sh` (paste-a-config receiver; refuses if a config exists; unverified). It does not gate reachability of `10.104.0.0/24`.
- The old `ssh.service`→WireGuard dependency was removed as redundant once `ssh.socket`+`FreeBind` existed — a nonexistent address can't receive packets anyway.

### Assorted real-hardware gotchas

- A Jinja `{% if %}` tag on its own under-indented line inside a YAML `content: |` block breaks parsing of files copied verbatim — fold tags onto content lines.
- Hairpin NAT: OUTPUT + DNAT to the real address, never OUTPUT + REDIRECT.
- Beware `trim_blocks`/`lstrip_blocks` whitespace corruption with conditional blocks in rendered config templates.
