#!/usr/bin/env bash
# Vigil Blue installer for a customer's Linux machine with Docker.
#
# It installs exactly one release, the one it was published with. Everything it downloads is
# private and needs a customer deploy token from Valiant Solutions, which can only read
# container images. Each image is fetched by its sha256 digest, so a changed one is refused.
#
# © Valiant Solutions. Provided solely for installing Vigil Blue.
set -euo pipefail
umask 077

# Stamped by the release workflow. "__UNRELEASED__" means a developer's copy, which uses
# images already on the machine, named by VIGIL_BUNDLE_IMAGE, and logs in to nothing.
RELEASE_VERSION="v0.1.0-rc.3"
BUNDLE_IMAGE="ghcr.io/valiantsolutions/vigil-blue@sha256:6932c43bffac49abecf6d0a57441b320894f64067161f4b6b95148c62647d9c7"

REGISTRY="ghcr.io"
START_TIMEOUT=600
SETTLE_SECONDS=20
WORK_DIR=""
CONTAINER=""
BACKUP_DIR=""
NEW_SECRETS=""

say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

cleanup() {
  if [ -n "$CONTAINER" ]; then docker rm "$CONTAINER" >/dev/null 2>&1 || true; fi
  # Holds the registry sign-in while installing, and half-written settings.
  if [ -n "$WORK_DIR" ]; then rm -rf -- "$WORK_DIR"; fi
}
trap cleanup EXIT

usage() {
  cat <<EOF
Vigil Blue installer ${RELEASE_VERSION}
Usage: ./vigil-blue.sh <command>, from the directory Vigil Blue lives in

  install   Download this release and create .env. Starts nothing.
  start     Check .env, create any missing secrets, start Vigil Blue and wait until ready.
  status    Show the installed release and each service's state.
  upgrade   Back up, replace an older release with this one, and start it.
  backup    Save both databases, all settings and the release's files under backups/.
  restore   Put a backup back: ./vigil-blue.sh restore backups/<name>
  version   Print this installer's release.

VIGIL_DEPLOY_TOKEN  Customer deploy token for 'install' and 'upgrade'. Asked for when not set.
EOF
}

released() { [ "$RELEASE_VERSION" != "__UNRELEASED__" ]; }

need_docker() {
  command -v docker >/dev/null 2>&1 || die "Docker is not installed"
  docker info >/dev/null 2>&1 || die "Docker is not running, or this user may not use it"
  docker compose version >/dev/null 2>&1 || die "the Docker Compose plugin is not installed"
}

need_install() {
  [ -f docker-compose.yml ] && [ -f release/version ] ||
    die "Vigil Blue is not installed in this directory; run './vigil-blue.sh install' first"
}

# The value of one .env setting, or nothing. Never sources the file.
setting() { sed -n "s/^$1=//p" .env | tail -n 1; }

set_setting() {
  local name="$1" value="$2" next
  next="$(mktemp ./.env.next.XXXXXX)"
  # The value travels in the environment: never in an argument, never as awk text.
  if ! VALUE="$value" awk -v name="$name" '
    index($0, name "=") == 1 { if (!done) print name "=" ENVIRON["VALUE"]; done = 1; next }
    { print }
    END { if (!done) print name "=" ENVIRON["VALUE"] }' .env > "$next"; then
    rm -f -- "$next"
    die "could not write .env"
  fi
  mv -f -- "$next" .env
}

random_secret() {
  case "$1" in
    hex) openssl rand -hex 32 ;;
    password) openssl rand -hex 10 ;;
    fernet) openssl rand -base64 32 | tr '+/' '-_' ;;
    *) die "this release asks for an unknown kind of secret: $1" ;;
  esac
}

# Fill in each secret that is missing. One that is set is never changed.
ensure_secrets() {
  local name kind value pair
  command -v openssl >/dev/null 2>&1 || die "openssl is not installed"
  while read -r name kind; do
    [ -z "$(setting "$name")" ] || continue
    NEW_SECRETS=yes
    value="$(random_secret "$kind")"
    [ "${#value}" -ge 20 ] || die "openssl did not return a secret for ${name}"
    set_setting "$name" "$value"
  done < release/secrets.list
  # The key pair that seals tool keys typed into the console: the gateway alone can open them.
  if [ -z "$(setting VIGIL_SECRET_EGRESS_CREDENTIAL_KEY)" ]; then
    [ -z "$(setting VIGIL_CONNECTOR_CREDENTIAL_PUBLIC_KEY)" ] ||
      die "VIGIL_SECRET_EGRESS_CREDENTIAL_KEY is missing but its public half is set; restore it from your backup of .env"
    NEW_SECRETS=yes
    pair="$(docker run --rm --network none "$(head -n 1 release/images.list)" \
      python -m vigil_security.sealed_credentials)"
    for name in VIGIL_CONNECTOR_CREDENTIAL_PUBLIC_KEY VIGIL_SECRET_EGRESS_CREDENTIAL_KEY; do
      value="$(printf '%s\n' "$pair" | sed -n "s/^${name}=//p")"
      [ -n "$value" ] || die "could not create ${name}"
      set_setting "$name" "$value"
    done
  fi
}

# Whether the port of an address that has one exists.
port_exists() {
  local port="${1#*://}"
  port="${port%%/*}"
  port="$((10#${port##*:}))"
  [ "$port" -ge 1 ] && [ "$port" -le 65535 ]
}

check_settings() {
  local name value missing="" host='[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?'
  for name in VIGIL_PUBLIC_URL VIGIL_LLM_ENDPOINT VIGIL_LLM_MODEL VIGIL_LLM_API_KEY; do
    value="$(setting "$name")"
    [ -n "$value" ] || missing="${missing} ${name}"
    # Compose would expand or strip these, and Vigil Blue would see something else.
    case "$value" in *[[:space:]\$\'\"\#\\]*) die "${name} in .env has a space, quote, \$, # or \\ in it" ;; esac
  done
  [ -z "$missing" ] || die "fill in these settings in .env:${missing}"

  for name in VIGIL_PUBLIC_URL VIGIL_LLM_ENDPOINT; do
    [[ ! "$(setting "$name")" =~ ^https?://[^/:]*:[0-9]+(/|$) ]] || port_exists "$(setting "$name")" ||
      die "${name} has a port that does not exist. Ports go from 1 to 65535"
  done
  value="$(setting VIGIL_PUBLIC_URL)"
  [[ "$value" =~ ^https://${host}$ || "$value" =~ ^http://localhost(:[0-9]{1,5})?$ ]] ||
    die "VIGIL_PUBLIC_URL must look like https://vigil.agency.gov, with no path or final slash"
  set_setting VIGIL_PUBLIC_SCHEME "${value%%://*}"

  value="$(setting VIGIL_LLM_ENDPOINT)"
  [[ "$value" =~ ^https://${host}(/[A-Za-z0-9._/-]*)?$ ]] ||
    die "VIGIL_LLM_ENDPOINT must be an https:// address"
  value="${value%/}"
  [[ "$value" != */v1 ]] || die "leave /v1 off the end of VIGIL_LLM_ENDPOINT"
  if printf '%s' "$value" | grep -qiE '^https://([a-z0-9-]+\.)*openai\.com([:/]|$)'; then
    die "VIGIL_LLM_ENDPOINT is commercial OpenAI, which must never receive customer data"
  fi
  [[ "$(setting VIGIL_LLM_MODEL)" =~ ^[A-Za-z0-9._:/@-]+$ ]] ||
    die "VIGIL_LLM_MODEL has characters a model name cannot have"
}

# Vigil Blue starts without a SIEM only when it is given no SIEM file at all.
point_at_siem_file() {
  if grep -qE '^backends:[[:space:]]*(\{\}|null|~)?[[:space:]]*(#.*)?$' config/siem-backends.yaml &&
    ! grep -qE '^[[:space:]]+[^#[:space:]]' config/siem-backends.yaml; then
    set_setting VIGIL_SIEM_BACKENDS ""
    say "Note: no SIEM is set up in config/siem-backends.yaml yet."
  else
    set_setting VIGIL_SIEM_BACKENDS /app/deploy/compose/siem-backends.yaml
  fi
}

# The release decides which agents exist, .env decides the endpoint and model.
write_llm_profile() {
  local endpoint model
  endpoint="$(setting VIGIL_LLM_ENDPOINT)"
  model="$(setting VIGIL_LLM_MODEL)"
  # check_settings allows no '|', '&' or '\' in either value.
  sed -e "s|<approved-model-endpoint>|${endpoint%/}|g" -e "s|<approved-model>|${model}|g" \
    release/llm-providers.template.yaml > config/llm-providers.yaml.next
  chmod 644 config/llm-providers.yaml.next
  # A new file, never a rewrite in place: a service must not read one that is half replaced.
  mv -f -- config/llm-providers.yaml.next config/llm-providers.yaml
}

# Writes the public list and the certificates in $2 to $3, or says why $2 cannot be used.
add_own_certificates() {
  local told
  [ -f "$2" ] && [ -r "$2" ] || die "$2 is not a file this user can read"
  if ! told="$(docker run --rm -i --network none "$1" \
    python -m vigil_security.trusted_certificates < "$2" 2>&1 > "$3")"; then
    rm -f -- "$3"
    die "$2 cannot be used: ${told}"
  fi
  say "$told"
}

# Every service checks certificates against this file: the public list, then the customer's own
# certificate authority when they saved one as config/private-ca.pem. Takes the images list of
# the release to run, so an upgrade finds a file it cannot use before it stops anything.
write_trusted_certificates() {
  local image own=config/private-ca.pem next=config/trusted-certificates.pem.next
  image="$(head -n 1 "$1")"
  if [ -L "$own" ] || [ -e "$own" ]; then
    add_own_certificates "$image" "$own" "$next"
  elif ! docker run --rm --network none "$image" \
    python -m vigil_security.trusted_certificates --public-only > "$next"; then
    rm -f -- "$next"
    die "could not write the list of trusted certificates"
  fi
  chmod 644 "$next"
  mv -f -- "$next" config/trusted-certificates.pem
}

# A release from before this list has nothing that reads it or writes it. `restore` can put one
# back, and it must still start.
uses_trusted_certificates() { grep -q 'config/trusted-certificates\.pem' "$1"; }

# Services read these files only when they start, and Compose restarts one only when its own
# definition changes. Every service carries this digest, so a changed file restarts them.
note_config() {
  local digest files=(release config/*.yaml)
  if uses_trusted_certificates docker-compose.yml; then files+=(config/trusted-certificates.pem); fi
  digest="$(find "${files[@]}" -type f | LC_ALL=C sort | while IFS= read -r file; do
    printf '%s\n' "$file"
    cat -- "$file"
  done | openssl dgst -sha256 | sed 's/^.*= *//')"
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || die "could not read the settings files"
  set_setting VIGIL_CONFIG_DIGEST "$digest"
}

sign_in() {
  local token="${VIGIL_DEPLOY_TOKEN:-}"
  if [ -z "$token" ]; then
    { : < /dev/tty; } 2>/dev/null || die "set VIGIL_DEPLOY_TOKEN; there is no terminal to ask on"
    read -rsp 'Deploy token: ' token < /dev/tty
    printf '\n' >&2
  fi
  [ -n "$token" ] || die "no deploy token given"
  # A sign-in of its own, deleted on exit: the token never reaches ~/.docker/config.json.
  # The registry reads the account from the token; the name is only a label.
  printf '%s' "$token" | docker --config "$WORK_DIR/docker" login "$REGISTRY" \
    -u vigil-blue-customer --password-stdin >/dev/null 2>"$WORK_DIR/login.log" ||
    die "the registry refused the deploy token: $(tail -n 1 "$WORK_DIR/login.log")"
}

fetch() {
  if ! released; then
    docker image inspect "$1" >/dev/null 2>&1 || die "developer copy: image $1 is not on this machine"
    return 0
  fi
  say "Downloading ${1%%@*}..."
  docker --config "$WORK_DIR/docker" pull --quiet "$1" >/dev/null || die "could not download $1"
}

# Fetch this release's files to $WORK_DIR/bundle, and every image they name.
download_release() {
  local bundle="$BUNDLE_IMAGE" image
  WORK_DIR="$(mktemp -d)"
  if released; then
    sign_in
  else
    bundle="${VIGIL_BUNDLE_IMAGE:-}"
    [ -n "$bundle" ] || die "developer copy: set VIGIL_BUNDLE_IMAGE"
  fi
  fetch "$bundle"
  # A stopped container, only to copy files from. The image has no command to run.
  CONTAINER="$(docker create "$bundle" none)"
  docker cp --quiet "${CONTAINER}:/bundle" "$WORK_DIR/bundle"
  while read -r image; do fetch "$image"; done < "$WORK_DIR/bundle/release/images.list"
}

# Vigil Blue's services do not run as root, so they must be able to read these.
set_modes() {
  chmod -R u=rwX,go=rX release
  chmod 755 config
  # Never opened, not even for a moment: the file of tool keys, and .env.
  find config -type f ! -name 'tool-secrets.env*' -exec chmod 644 {} +
  chmod 600 .env config/tool-secrets.env*
}

cmd_install() {
  local name
  need_docker
  [ ! -e docker-compose.yml ] ||
    die "Vigil Blue is already installed here. To replace it with this release, run './vigil-blue.sh upgrade'"
  download_release

  rm -rf -- release
  cp -R "$WORK_DIR/bundle/release" release
  mkdir -p config backups
  # An earlier attempt's settings are kept.
  for name in "$WORK_DIR"/bundle/config/*; do
    [ -e "config/${name##*/}" ] || cp "$name" config/
  done
  [ -e .env ] || cp release/env.template .env
  set_modes
  # Last, because its presence means the install finished.
  cp "$WORK_DIR/bundle/docker-compose.yml" docker-compose.yml
  say "Installed Vigil Blue $(cut -d' ' -f1 release/version). It is not running yet."
  say "Next: fill in the settings at the top of .env, then run ./vigil-blue.sh start"
}

cmd_start() {
  local failing first_start=""
  need_docker
  need_install
  [ -f .env ] || die ".env is missing; restore it from your backup"
  chmod 600 .env
  check_settings
  [ -n "$(setting VIGIL_FIRST_ADMIN_PASSWORD)" ] || first_start=yes
  # Before anything is created: a file it refuses leaves the install as it was.
  if uses_trusted_certificates docker-compose.yml; then
    write_trusted_certificates release/images.list
  fi
  ensure_secrets
  write_llm_profile
  point_at_siem_file
  note_config
  say "Starting Vigil Blue. The first start takes a few minutes."
  if ! docker compose up -d --wait --wait-timeout "$START_TIMEOUT"; then
    docker compose ps -a >&2 || true
    die "Vigil Blue did not become ready. See: docker compose logs"
  fi
  # Several services have no health check, so one that keeps failing still counts as started.
  sleep "$SETTLE_SECONDS"
  failing="$(docker compose ps -a --format '{{.Service}} {{.State}} {{.ExitCode}}' |
    awk '$2 == "restarting" || ($2 == "exited" && $3 != 0) { printf " %s", $1 }')"
  [ -z "$failing" ] || die "these services keep failing:${failing}. See: docker compose logs${failing}"
  say "Vigil Blue is running at $(setting VIGIL_PUBLIC_URL)"
  if [ -n "$first_start" ]; then
    say "First sign-in: user vigil-admin, password VIGIL_FIRST_ADMIN_PASSWORD in .env. You choose a new one."
  fi
  [ -z "$NEW_SECRETS" ] || say "New secrets were added to .env. Back up .env now, somewhere safe. Its secrets cannot be recovered."
}

# A version as text that sorts in release order: a -rc.N comes before its final release.
version_key() {
  printf '%s\n' "$1" | awk -F'[v.-]' '{ printf "%06d%06d%06d%06d", $2, $3, $4, ($5 == "rc" ? $6 : 999999) }'
}

# Put the new release's settings files beside the customer's. One they never changed is
# replaced. One they did is kept, and the new version is saved next to it as <name>.new.
merge_config() {
  local new="$1" file name
  for file in "$new"/config/*; do
    name="${file##*/}"
    if [ ! -e "config/$name" ] || cmp -s "config/$name" "release/config-as-shipped/$name"; then
      cp "$file" "config/$name"
    elif ! cmp -s "$file" "release/config-as-shipped/$name"; then
      cp "$file" "config/$name.new"
      say "This release changes config/${name}, and so have you. Yours is kept; compare it with config/${name}.new"
    fi
  done
}

cmd_upgrade() {
  local new from to line name others backup
  need_docker
  need_install
  [ -f .env ] || die ".env is missing; restore it from your backup"
  download_release
  new="$WORK_DIR/bundle"
  from="$(cut -d' ' -f1 release/version)"
  to="$(cut -d' ' -f1 "$new/release/version")"
  # The same release again is allowed, so an interrupted upgrade can be repeated.
  [[ ! "$(version_key "$to")" < "$(version_key "$from")" ]] ||
    die "${from} is installed, which is newer than ${to}. To go back, restore a backup"
  cmp -s release/sign-in-flow.sha256 "$new/release/sign-in-flow.sha256" ||
    die "${to} changes how people sign in, which this installer cannot apply. Nothing was changed; contact Valiant Solutions"

  # Settings the new release adds, with their defaults. Checked while the old one still runs.
  while IFS= read -r line; do
    name="${line%%=*}"
    grep -q "^${name}=" .env || set_setting "$name" "${line#*=}"
  done < <(grep -E '^[A-Z0-9_]+=' "$new/release/env.template")
  check_settings
  write_trusted_certificates "$new/release/images.list"

  say "Stopping Vigil Blue ${from}..."
  others="$(docker compose config --services | grep -vx postgres)"
  # shellcheck disable=SC2086 # one word per service
  docker compose stop $others 2>/dev/null || die "could not stop Vigil Blue; nothing was changed"
  cmd_backup
  backup="$BACKUP_DIR"

  merge_config "$new"
  rm -rf -- release.next
  cp -R "$new/release" release.next
  rm -rf -- release
  mv release.next release
  cp "$new/docker-compose.yml" docker-compose.yml
  set_modes
  say "Installed Vigil Blue ${to}."
  say "If it does not start, go back to ${from} with: ./vigil-blue.sh restore ${backup}"
  cmd_start
}

cmd_restore() {
  local from="${1%/}" database answer
  need_docker
  need_install
  for database in vigil keycloak; do
    [ -s "$from/${database}.dump" ] || die "${from} is not a complete backup: no ${database}.dump"
  done
  [ -f "$from/.env" ] && [ -d "$from/config" ] && [ -d "$from/release" ] &&
    [ -f "$from/docker-compose.yml" ] || die "${from} is not a complete backup"
  # A backup holds no images. Check before anything is replaced.
  while read -r answer; do
    docker image inspect "$answer" >/dev/null 2>&1 ||
      die "this machine no longer has the images of $(cut -d' ' -f1 "$from/release/version"). Run that release's installer in an empty directory first"
  done < "$from/release/images.list"

  # Starting refuses settings this installer does not take, and an authority that has expired
  # since the backup. Checked on copies: the backup stays as it is.
  WORK_DIR="$(mktemp -d)"
  cp "$from/.env" "$WORK_DIR/.env"
  (cd "$WORK_DIR" && check_settings) ||
    die "${from}/.env cannot be used. Nothing was changed. Correct it there, then restore again"
  answer="$from/config/private-ca.pem"
  if uses_trusted_certificates "$from/docker-compose.yml" && { [ -L "$answer" ] || [ -e "$answer" ]; }; then
    add_own_certificates "$(head -n 1 "$from/release/images.list")" "$answer" "$WORK_DIR/trusted.pem" >/dev/null
  fi

  say "This replaces all Vigil Blue data and settings here with ${from}. Anything newer is lost."
  answer="${VIGIL_CONFIRM_RESTORE:-}"
  if [ -z "$answer" ]; then
    { : < /dev/tty; } 2>/dev/null || die "set VIGIL_CONFIRM_RESTORE=yes; there is no terminal to ask on"
    read -rp 'Type yes to continue: ' answer < /dev/tty
  fi
  [ "$answer" = yes ] || die "nothing was changed"

  docker compose down --remove-orphans
  rm -rf -- release config
  cp -R "$from/release" "$from/config" .
  cp "$from/.env" .env
  cp "$from/docker-compose.yml" docker-compose.yml
  set_modes
  docker compose up -d --wait --wait-timeout "$START_TIMEOUT" postgres
  # The databases' owners must exist before their tables come back.
  docker compose run --rm db-keycloak >/dev/null || die "could not prepare the databases"
  for database in vigil keycloak; do
    docker compose exec -T postgres dropdb -U vigil --maintenance-db postgres --force "$database"
    docker compose exec -T postgres createdb -U vigil --maintenance-db postgres "$database"
    docker compose exec -T postgres pg_restore -U vigil -d "$database" --exit-on-error \
      < "$from/${database}.dump" || die "could not restore the ${database} database"
  done
  docker compose exec -T postgres psql -qU vigil -d postgres \
    -c 'ALTER DATABASE keycloak OWNER TO vigil_keycloak'
  say "Restored ${from}."
  cmd_start
}

cmd_status() {
  need_docker
  need_install
  say "Vigil Blue $(cat release/version)"
  docker compose ps -a
}

cmd_backup() {
  local dir database
  need_docker
  need_install
  docker compose up -d --wait --wait-timeout "$START_TIMEOUT" postgres 2>/dev/null ||
    die "the database is not running"
  dir="backups/$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p backups
  mkdir "$dir"
  for database in vigil keycloak; do
    docker compose exec -T postgres pg_dump -U vigil -Fc "$database" > "$dir/${database}.dump.part" ||
      die "could not save the ${database} database; ${dir} is incomplete"
    mv "$dir/${database}.dump.part" "$dir/${database}.dump"
  done
  cp -R .env config release docker-compose.yml "$dir/"
  # A link would be lost with the file it leads to.
  if [ -L config/private-ca.pem ] && [ -f config/private-ca.pem ]; then
    rm -f -- "$dir/config/private-ca.pem"
    cp config/private-ca.pem "$dir/config/private-ca.pem"
  fi
  BACKUP_DIR="$dir"
  say "Saved to ${dir}. It holds every secret and all case data: move it somewhere safe."
}

if [ "${1:-}" = restore ]; then
  [ $# -eq 2 ] || die "name the backup: ./vigil-blue.sh restore backups/<name>"
  cmd_restore "$2"
  exit 0
fi
[ $# -eq 1 ] || { usage >&2; exit 1; }
case "$1" in
  install) cmd_install ;;
  start) cmd_start ;;
  status) cmd_status ;;
  upgrade) cmd_upgrade ;;
  backup) cmd_backup ;;
  version) say "$RELEASE_VERSION" ;;
  -h | --help | help) usage ;;
  *) usage >&2; exit 1 ;;
esac
