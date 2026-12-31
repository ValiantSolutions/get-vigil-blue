# Vigil Blue installer

<!-- Written by the Vigil Blue release. Changes made here are overwritten by the next one. -->

`vigil-blue.sh` installs Vigil Blue `v0.1.0-rc.3` on a Linux machine with Docker.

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
curl -fLO https://raw.githubusercontent.com/ValiantSolutions/get-vigil-blue/v0.1.0-rc.3/vigil-blue.sh
```

Check the script before you run it. Its sha256 must be the value Valiant Solutions sent you:

```bash
echo "08f2f49ab4494ec32fd1f7112223ae769fbb786ca0a60b2b4d48e0769fbf55ca  vigil-blue.sh" | sha256sum --check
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

## If your tools or AI model use your own certificate authority

Vigil Blue checks the certificate of everything it connects to. It trusts the public certificate
authorities. If your organization runs its own, add it:

1. Get its root certificate, and any intermediate ones, in PEM format (a text file that starts
   with `-----BEGIN CERTIFICATE-----`). You never need a private key for this.
2. Put them all in one file, `config/private-ca.pem`.
3. Run `./vigil-blue.sh start`.

`start` checks the file. If it refuses it, it says why and changes nothing. If not, it lists
every certificate it added: check that yours are all there. It also tells you when a certificate
belongs to one server and is not an authority's. Vigil Blue then trusts any server
with a certificate from that authority. Upgrades and backups keep the file. To replace the
certificates, change the file and run `start` again. To remove them, delete it and run `start`.

Your AI model's address must start with `https://`, even when it runs on this machine and needs no
key. The model must be a reasoning model: Vigil Blue sends `reasoning_effort` with every request.

Some model servers, Ollama among them, only speak plain HTTP. Put a small HTTPS proxy in front, on
the same machine as the model, and keep the model itself listening on `127.0.0.1` only. With nginx:

```nginx
server {
    listen 8443 ssl;
    server_name llm.agency.internal;
    ssl_certificate     /etc/nginx/tls/llm.agency.internal.pem;  # its certificate, then any intermediate
    ssl_certificate_key /etc/nginx/tls/llm.agency.internal.key;

    location / {
        proxy_pass http://127.0.0.1:11434;
        proxy_set_header Host localhost:11434;
        proxy_read_timeout 600s;   # a long answer can take minutes
        client_max_body_size 20m;  # a large investigation prompt
    }
}
```

Then set `VIGIL_LLM_ENDPOINT` to that name and port, such as `https://llm.agency.internal:8443`. The
name must be in your DNS and lead to that machine: Vigil Blue looks it up from inside its containers,
so `localhost` and the machine's own `/etc/hosts` do not work. If the model needs no key, set
`VIGIL_LLM_API_KEY` to any word.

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
