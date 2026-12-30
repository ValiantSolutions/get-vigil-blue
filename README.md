# Vigil Blue installer

<!-- Written by the Vigil Blue release. Changes made here are overwritten by the next one. -->

`vigil-blue.sh` installs Vigil Blue `v0.1.0-rc.1` on a Linux machine with Docker.

This script is public, but Vigil Blue is not. Everything the script downloads needs a customer
deploy token from Valiant Solutions. The token can only read container images.

The only official source for this script is `github.com/ValiantSolutions/get-vigil-blue`.

## What you need

- A 64-bit Intel or AMD Linux machine with Docker Engine and the Docker Compose plugin, `openssl`
  and `curl`.
- Outbound HTTPS to `ghcr.io` and `pkg-containers.githubusercontent.com` while installing.
- An HTTPS address for Vigil Blue, answered by your load balancer. It must pass requests to this
  machine with the original `Host` header.
- The address, model name and key of your approved AI model endpoint.
- Your customer deploy token.

## Install

Use a new, empty directory. Vigil Blue's settings, secrets and backups will live there.

```bash
mkdir vigil-blue && cd vigil-blue
curl -fLO https://raw.githubusercontent.com/ValiantSolutions/get-vigil-blue/v0.1.0-rc.1/vigil-blue.sh
```

Check the script before you run it. Its sha256 must be the value Valiant Solutions sent you:

```bash
echo "6051b08f93bbfff72c7a8d9080c7cccdf5605a7a56575bd11f579defb60337b1  vigil-blue.sh" | sha256sum --check
less vigil-blue.sh
```

Download the release. The script asks for your deploy token and does not store it.

```bash
chmod +x vigil-blue.sh
./vigil-blue.sh install
```

Fill in the settings at the top of `.env`, then start Vigil Blue:

```bash
./vigil-blue.sh start
```

Sign in at your address as `vigil-admin`. The first password is `VIGIL_FIRST_ADMIN_PASSWORD` in
`.env`, and you choose a new one straight away.

## After installing

- **Back up `.env` somewhere safe.** It holds secrets that cannot be recovered.
- `./vigil-blue.sh backup` saves both databases and your settings under `backups/`. Move each
  backup off the machine.
- `./vigil-blue.sh status` shows the installed release and each service.
- Your SIEM and tools are set up in `config/`. Valiant Solutions will go through this with you.

## Upgrade

Download and check the new release's `vigil-blue.sh` in the same directory, replacing the old
one, then run:

```bash
./vigil-blue.sh upgrade
```

It downloads the new release, stops Vigil Blue, saves a backup and starts the new release. Your
`.env`, people and data are kept. If you have edited a file in `config/` that the new release
also changes, yours stays and the new version is saved beside it as `<name>.new`.

To go back, use the backup the upgrade names. Anything newer than the backup is lost:

```bash
./vigil-blue.sh restore backups/<name>
```
