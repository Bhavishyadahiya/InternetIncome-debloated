# docker-tun AppArmor profile

Install or load this profile on hosts whose kernel mediates `AF_UNIX` through AppArmor (such as Proxmox 9, Debian 13, and recent Ubuntu releases).

## Check if your host is affected

```sh
cat /sys/kernel/security/apparmor/features/network/af_unix
```

If that prints `yes`, the `docker-default` profile Docker generates can deny `AF_UNIX` sockets opened by containers, causing failures such as:

- `tun2socks` failing to start with `[ENGINE] failed to start: get mtu: permission denied`, leaving app containers sharing its network namespace stuck in `Created`
- App containers failing DNS lookups (`getaddrinfo() thread failed to start`) or local UNIX socket IPC (such as Xvfb/D-Bus in Bandwidth Sharing or Docker socket helpers)

If the file is missing or prints `no`, your host is not affected, and `internetIncome.sh` behaves identically to before without changing any AppArmor configuration.

## Automatic handling

On `--start`, `internetIncome.sh` checks whether Docker reports AppArmor support and whether `af_unix` mediation is enabled:

1. If `docker-tun` is already loaded in `/sys/kernel/security/apparmor/profiles`, it automatically passes `--security-opt apparmor=docker-tun` to containers.
2. If `af_unix` is `yes` and `docker-tun` is not yet loaded, it loads `apparmor/docker-tun` into the kernel, persists it to `/etc/apparmor.d/docker-tun` (so `apparmor.service` reloads it on boot), and passes `--security-opt apparmor=docker-tun`.
3. On hosts without AppArmor or without `af_unix` mediation, nothing is installed and no `--security-opt apparmor=...` flag is passed.

## Manual installation

From the repository root:

```sh
sudo cp apparmor/docker-tun /etc/apparmor.d/docker-tun
sudo apparmor_parser -r -W /etc/apparmor.d/docker-tun
grep -c '^docker-tun ' /sys/kernel/security/apparmor/profiles   # expect 1
```

If containers were already created before loading the profile, recreate them (the AppArmor profile is bound at container creation time):

```sh
sudo bash internetIncome.sh --delete
sudo bash internetIncome.sh --start
```

Verify the active profile on running containers:

```sh
sudo docker inspect --format '{{.Name}} {{.AppArmorProfile}}' $(sudo docker ps -q)
```

## Remove

```sh
sudo apparmor_parser -R /etc/apparmor.d/docker-tun
sudo rm /etc/apparmor.d/docker-tun
```

## What this profile is

This is Docker's `docker-default` profile with `abi <abi/4.0>,` declared and an explicit `unix,` rule. Declaring ABI 4.0 ensures `apparmor_parser` emits net-class policy matching kernels with `af_unix` mediation, and names `runc` in its signal and ptrace rules because ABI 4.0 mediates those peers strictly. All standard `docker-default` restrictions (`deny mount`, `/proc` and `/sys` write denials, and signal/ptrace scoping) remain intact, keeping confinement much tighter than `--security-opt apparmor=unconfined`.
