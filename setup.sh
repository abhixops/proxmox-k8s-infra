#!/usr/bin/env bash
# =============================================================================
# setup.sh - interactive configuration wizard for proxmox-k8s-infra
#
# Asks for Proxmox access, cluster topology (control planes / workers /
# load balancers), sizing, networking, SSH and NFS settings, then generates:
#
#   packer/credentials.auto.pkrvars.hcl   Packer template build settings
#   terraform/terraform.tfvars            VMs to clone (one entry per VM)
#   ansible/inventory/group_vars/all.yml  network / VIP / NFS keys updated
#
# With a Proxmox admin login it also auto-detects nodes, storage, bridges,
# ISOs and free VM IDs, and creates the API tokens for Packer and Terraform.
# The admin password is only held in memory for this run - never written.
#
# Usage:  ./setup.sh            interactive, writes files (backs up old ones)
#         ./setup.sh --dry-run  same questions, prints files, changes nothing
# Needs:  bash, curl, jq (or python3), openssl 3 / mkpasswd (password hash)
# =============================================================================
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKR_FILE="$ROOT/packer/credentials.auto.pkrvars.hcl"
TF_FILE="$ROOT/terraform/terraform.tfvars"
GV_FILE="$ROOT/ansible/inventory/group_vars/all.yml"

DRY_RUN=0
case "${1-}" in
  --dry-run) DRY_RUN=1 ;;
  -h | --help)
    sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0
    ;;
  "") ;;
  *)
    echo "Unknown option: $1 (try --help)" >&2; exit 1
    ;;
esac

# ----------------------------------------------------------------- output
if [ -t 1 ]; then
  B=$'\033[1m'
  DIM=$'\033[2m'
  RED=$'\033[31m'
  GRN=$'\033[32m'
  YEL=$'\033[33m'
  CYN=$'\033[36m'
  RST=$'\033[0m'
else
  B=""
  DIM=""
  RED=""
  GRN=""
  YEL=""
  CYN=""
  RST=""
fi
section() { printf '\n%s== %s ==%s\n' "$B$CYN" "$1" "$RST"; }
info() { printf '  %s\n' "$*"; }
ok() { printf '  %s✔%s %s\n' "$GRN" "$RST" "$*"; }
warn() { printf '  %s! %s%s\n' "$YEL" "$*" "$RST" >&2; }
die() {
  printf '%sERROR: %s%s\n' "$RED" "$*" "$RST" >&2; exit 1
}

# ----------------------------------------------------------------- prompts
# ask VAR "prompt" "default" [validator]
ask() {
  local __var=$1 __prompt=$2 __def=${3-} __val=${4-} __in="" __tries=0
  while true; do
    # Scripted (non-terminal) input: give up instead of re-asking forever
    if [ ! -t 0 ] && [ "$__tries" -ge 3 ]; then die "No valid answer for: $__prompt"; fi
    __tries=$((__tries + 1))
    if [ -n "$__def" ]; then
      read -r -p "  $__prompt [$__def]: " __in || { [ -n "$__def" ] || die "no input for: $__prompt"; }
    else
      read -r -p "  $__prompt: " __in || die "no input for: $__prompt"
    fi
    __in=${__in:-$__def}
    if [ -z "$__in" ]; then
      warn "A value is required."; continue
    fi
    case "$__in" in *\"*)
      warn "Double quotes are not allowed."; continue
      ;;
    esac
    if [ -n "$__val" ] && ! "$__val" "$__in"; then continue; fi
    printf -v "$__var" '%s' "$__in"
    return 0
  done
}

# ask_secret VAR "prompt"  (hidden input)
ask_secret() {
  local __var=$1 __prompt=$2 __in="" __tries=0
  while true; do
    if [ ! -t 0 ] && [ "$__tries" -ge 3 ]; then die "No valid answer for: $__prompt"; fi
    __tries=$((__tries + 1))
    read -r -s -p "  $__prompt: " __in || die "no input for: $__prompt"
    echo >&2
    [ -n "$__in" ] && break
    warn "A value is required."
  done
  printf -v "$__var" '%s' "$__in"
}

# ask_yn "question" default(y|n) -> exit status
ask_yn() {
  local __ans
  ask __ans "$1 (y/n)" "$2" v_yn
  case "$__ans" in [Yy]*) return 0 ;; *) return 1 ;; esac
}

# choose VAR "prompt" default item...   (accepts list number or literal value)
choose() {
  local __var=$1 __prompt=$2 __def=$3; shift 3
  local i=1 item __pick
  for item in "$@"; do
    printf '    %s%2d)%s %s\n' "$DIM" "$i" "$RST" "$item"
    i=$((i + 1))
  done
  ask __pick "$__prompt (number or name)" "$__def"
  if [[ $__pick =~ ^[0-9]+$ ]] && [ "$__pick" -ge 1 ] && [ "$__pick" -le $# ]; then
    eval "__pick=\${$__pick}"
  fi
  printf -v "$__var" '%s' "$__pick"
}

# ----------------------------------------------------------------- validators
v_yn() {
  case "$1" in [YyNn] | [Yy]es | [Nn]o) return 0 ;; esac
  warn "Answer y or n."; return 1
}
v_int() { [[ $1 =~ ^[0-9]+$ ]] || {
  warn "Enter a whole number."; return 1
}; }
v_nonneg() { v_int "$1"; }
v_pos() { v_int "$1" && [ "$1" -ge 1 ] || {
  warn "Must be at least 1."; return 1
}; }
v_odd() { v_pos "$1" && [ $(($1 % 2)) -eq 1 ] || {
  warn "Use an odd number (1, 3, 5) so etcd keeps quorum."; return 1
}; }
v_cores() { v_pos "$1" && [ "$1" -le 128 ] || {
  warn "1-128 cores."; return 1
}; }
v_mem() { v_int "$1" && [ "$1" -ge 512 ] || {
  warn "Memory in MiB, at least 512."; return 1
}; }
v_disk() { v_int "$1" && [ "$1" -ge "${MIN_DISK_GB:-8}" ] || {
  warn "Disk in GiB, at least ${MIN_DISK_GB:-8} (disks can't be smaller than the template's)."; return 1
}; }
v_diskif() { [[ $1 =~ ^(scsi|virtio|sata|ide)[0-9]+$ ]] || {
  warn "Use a disk slot like scsi0, virtio0 or sata0."; return 1
}; }
v_vmid() { v_int "$1" && [ "$1" -ge 100 ] && [ "$1" -le 999999999 ] || {
  warn "VM IDs are 100-999999999."; return 1
}; }
v_prefix() { v_int "$1" && [ "$1" -ge 8 ] && [ "$1" -le 30 ] || {
  warn "Prefix length 8-30."; return 1
}; }
v_name() { [[ $1 =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]] || {
  warn "Lowercase letters, digits and '-' only."; return 1
}; }
v_ip() {
  local a b c d
  [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || {
    warn "Not an IPv4 address."; return 1
  }
  IFS=. read -r a b c d <<<"$1"
  [ "$a" -le 255 ] && [ "$b" -le 255 ] && [ "$c" -le 255 ] && [ "$d" -le 255 ] || {
    warn "Octets must be 0-255."; return 1
  }
}
v_cidr() { [[ $1 =~ ^[0-9.]+/[0-9]{1,2}$ ]] && v_ip "${1%/*}" || {
  warn "Use CIDR form, e.g. 192.168.0.0/16."; return 1
}; }
v_cidrs() {
  local c
  for c in ${1//,/ }; do v_cidr "$c" || return 1; done
}
v_ips() {
  local c
  for c in ${1//,/ }; do v_ip "$c" || return 1; done
}
v_path() { [[ $1 == /* ]] || {
  warn "Must be an absolute path."; return 1
}; }
v_file() { [ -f "${1/#\~/$HOME}" ] || {
  warn "File not found: $1"; return 1
}; }
v_pubkey() { v_file "$1" && grep -qE '^(ssh-|ecdsa-|sk-)' "${1/#\~/$HOME}" || {
  warn "Not an SSH public key file."; return 1
}; }
v_url() { [[ $1 =~ ^https?://[^/]+ ]] || {
  warn "Use https://host:8006"; return 1
}; }

# ----------------------------------------------------------------- IP math
ip2int() {
  local a b c d
  IFS=. read -r a b c d <<<"$1"
  echo $(((a << 24) + (b << 16) + (c << 8) + d))
}
int2ip() {
  local n=$1
  echo "$(((n >> 24) & 255)).$(((n >> 16) & 255)).$(((n >> 8) & 255)).$((n & 255))"
}
netmask() { echo $(((0xFFFFFFFF << (32 - $1)) & 0xFFFFFFFF)); }
network_of() { int2ip $(($(ip2int "$1") & $(netmask "$2"))); }
in_subnet() { [ $(($(ip2int "$1") & $(netmask "$3"))) -eq $(($(ip2int "$2") & $(netmask "$3"))) ]; }

# ----------------------------------------------------------------- JSON
if command -v jq >/dev/null 2>&1; then
  jget() { jq -r "$1"; }
elif command -v python3 >/dev/null 2>&1; then
  # Minimal jq subset via python: supports the simple paths used below
  jget() { python3 -c '
import json,sys,re
expr=sys.argv[1]; d=json.load(sys.stdin)
def walk(v,parts):
    if not parts: return [v]
    p,rest=parts[0],parts[1:]
    if p=="[]": return [x for i in (v or []) for x in walk(i,rest)]
    return walk((v or {}).get(p) if isinstance(v,dict) else None,rest)
parts=[p for p in re.split(r"\.|(\[\])",expr.split("|")[0].split("//")[0].strip()) if p]
for x in walk(d,parts):
    print("" if x is None else x)' "$1"; }
else
  die "Need jq or python3 to talk to the Proxmox API."
fi

# ----------------------------------------------------------------- Proxmox API
PVE_URL=""
PVE_API=""
TICKET=""
CSRF=""
CURL_TLS=()
pve() { # pve METHOD /path [curl data args...]  -> JSON body on stdout
  local m=$1 p=$2 tmp code; shift 2
  tmp=$(mktemp)
  code=$(curl -sS ${CURL_TLS[@]+"${CURL_TLS[@]}"} -o "$tmp" -w '%{http_code}' -X "$m" \
    -b "PVEAuthCookie=$TICKET" -H "CSRFPreventionToken: $CSRF" "$PVE_API$p" "$@") || {
      rm -f "$tmp"; return 1
    }
  if [ "${code:0:1}" != "2" ]; then
    printf '%s %s -> HTTP %s: %s\n' "$m" "$p" "$code" "$(head -c 300 "$tmp")" >&2
    rm -f "$tmp"; return 1
  fi
  cat "$tmp"
  rm -f "$tmp"
}

pve_login() { # user password
  local body
  body=$(curl -sS ${CURL_TLS[@]+"${CURL_TLS[@]}"} --max-time 15 "$PVE_API/access/ticket" \
    --data-urlencode "username=$1" --data-urlencode "password=$2") || return 1
  TICKET=$(printf '%s' "$body" | jget '.data.ticket // empty' 2>/dev/null || true)
  CSRF=$(printf '%s' "$body" | jget '.data.CSRFPreventionToken // empty' 2>/dev/null || true)
  [ -n "$TICKET" ] && [ "$TICKET" != "null" ]
}

# ensure_token USER ROLE "PRIVS" TOKENID -> prints secret
ensure_token() {
  local user=$1 role=$2 privs=$3 tid=$4 body secret
  if pve GET "/access/roles/$role" >/dev/null 2>&1; then
    pve PUT "/access/roles/$role" --data-urlencode "privs=$privs" >/dev/null
  else
    pve POST /access/roles --data-urlencode "roleid=$role" --data-urlencode "privs=$privs" >/dev/null
  fi
  pve GET "/access/users/$user" >/dev/null 2>&1 ||
    pve POST /access/users --data-urlencode "userid=$user" --data-urlencode "comment=created by setup.sh" >/dev/null
  pve PUT /access/acl --data-urlencode "path=/" --data-urlencode "roles=$role" --data-urlencode "users=$user" >/dev/null
  pve DELETE "/access/users/$user/token/$tid" >/dev/null 2>&1 || true
  body=$(pve POST "/access/users/$user/token/$tid" --data-urlencode "privsep=0" \
    --data-urlencode "comment=created by setup.sh $(date +%F)")
  secret=$(printf '%s' "$body" | jget '.data.value')
  [ -n "$secret" ] && [ "$secret" != "null" ] || return 1
  printf '%s' "$secret"
}

# ----------------------------------------------------------------- OS / deps
OS_NAME=$(uname -s)
OS_FAMILY=other # macos | debian | rhel | other
if [ "$OS_NAME" = "Darwin" ]; then
  OS_FAMILY=macos
elif [ -r /etc/os-release ]; then
  # shellcheck disable=SC1091
  OS_IDS=$(. /etc/os-release && echo "${ID:-} ${ID_LIKE:-}")
  case " $OS_IDS " in
    *" debian "* | *" ubuntu "*) OS_FAMILY=debian ;;
    *" rhel "* | *" fedora "* | *" centos "*) OS_FAMILY=rhel ;;
  esac
fi

install_hint() { # package names per OS family for: curl jq openssl
  case "$OS_FAMILY" in
    macos) echo "brew install $*" ;;
    debian) echo "sudo apt-get install -y $*" ;;
    rhel) echo "sudo dnf install -y $*" ;;
    *) echo "install: $*" ;;
  esac
}

# Bash >= 3.2 (macOS ships 3.2; Ubuntu/RHEL ship 4.x/5.x)
if [ -z "${BASH_VERSINFO-}" ] || [ "${BASH_VERSINFO[0]}" -lt 3 ] ||
  { [ "${BASH_VERSINFO[0]}" -eq 3 ] && [ "${BASH_VERSINFO[1]}" -lt 2 ]; }; then
  echo "setup.sh needs bash 3.2 or newer (run it as: bash setup.sh)" >&2; exit 1
fi

MISSING=""
command -v curl >/dev/null 2>&1 || MISSING="$MISSING curl"
command -v awk >/dev/null 2>&1 || MISSING="$MISSING gawk"
if ! command -v jq >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then MISSING="$MISSING jq"; fi
[ -z "$MISSING" ] || {
  echo "Missing required tools:$MISSING" >&2
  echo "  $(install_hint $MISSING)" >&2; exit 1
}

# ----------------------------------------------------------------- helpers
is_sha512_crypt() {
  case "$1" in '$6$'*) return 0 ;; esac; return 1
}

sha512_hash() { # password -> $6$ crypt hash, trying each tool and checking its output
  local o h
  # OpenSSL >= 1.1.1 (Ubuntu 18.04+, RHEL 8+, Homebrew). macOS's LibreSSL lacks -6.
  for o in openssl /opt/homebrew/opt/openssl@3/bin/openssl /usr/local/opt/openssl@3/bin/openssl \
    /opt/homebrew/bin/openssl /usr/local/bin/openssl; do
    command -v "$o" >/dev/null 2>&1 || continue
    h=$("$o" passwd -6 "$1" 2>/dev/null) && is_sha512_crypt "$h" && {
      echo "$h"; return 0
    }
  done
  # Debian/Ubuntu mkpasswd (package "whois"). RHEL's mkpasswd (from "expect") is a
  # different tool - the $6$ output check rejects it.
  if command -v mkpasswd >/dev/null 2>&1; then
    h=$(mkpasswd -m sha-512 "$1" 2>/dev/null) && is_sha512_crypt "$h" && {
      echo "$h"; return 0
    }
  fi
  # Python's crypt module (removed in Python 3.13)
  if command -v python3 >/dev/null 2>&1; then
    h=$(python3 -c 'import crypt,sys; print(crypt.crypt(sys.argv[1], crypt.mksalt(crypt.METHOD_SHA512)))' "$1" 2>/dev/null) &&
      is_sha512_crypt "$h" && {
        echo "$h"; return 0
      }
  fi
  return 1
}

rand_pw() { LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 24 || true; }

local_ip_towards() { # best-effort: this machine's source IP towards $1
  local dst=$1 ifc
  if [ "$OS_NAME" = "Darwin" ]; then
    ifc=$(route -n get "$dst" 2>/dev/null | awk '/interface:/{print $2}')
    [ -n "$ifc" ] && ipconfig getifaddr "$ifc" 2>/dev/null
  elif command -v ip >/dev/null 2>&1; then
    ip route get "$dst" 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="src") {print $(i+1); exit}}'
  elif command -v hostname >/dev/null 2>&1; then
    hostname -I 2>/dev/null | awk '{print $1}'
  fi
}

# Retry loops: with scripted (non-terminal) input, stop instead of spinning forever
_LOOP_N=0
loop_guard() {
  _LOOP_N=$((_LOOP_N + 1))
  [ -t 0 ] || [ "$_LOOP_N" -lt 25 ] || die "Too many invalid answers (non-interactive input)."
}

dmax() { if [ "$1" -ge "$2" ]; then echo "$1"; else echo "$2"; fi; }

# stdin: /cluster/resources JSON -> "vmid|name|node" for templates, by ID
list_templates() {
  if command -v jq >/dev/null 2>&1; then
    jq -r '.data[] | select(.template == 1) | "\(.vmid)|\(.name // "")|\(.node)"'
  else
    python3 -c 'import json,sys
for v in json.load(sys.stdin).get("data") or []:
    if v.get("template") == 1: print("%s|%s|%s" % (v["vmid"], v.get("name", ""), v["node"]))'
  fi | sort -t'|' -k1,1n
}

# inspect_template NODE ID -> sets TEMPLATE_DISK_IF / TEMPLATE_DISK_GB, warns on problems
inspect_template() {
  local node=$1 id=$2 cfg boot k v="" size found=0
  cfg=$(pve GET "/nodes/$node/qemu/$id/config") || die "Can't read VM $id on node $node - wrong ID or node?"
  [ "$(printf '%s' "$cfg" | jget '.data.template')" = "1" ] ||
    warn "VM $id isn't marked as a template. Cloning still works, but convert it to a template so it can't be started by accident."
  case "$(printf '%s' "$cfg" | jget '.data.agent')" in
    1* | *enabled=1*) ;;
    *) warn "QEMU guest agent isn't enabled on $id. The clones enable it, but the guest OS must have qemu-guest-agent installed or Terraform will wait forever." ;;
  esac
  case "$(printf '%s' "$cfg" | jget '.data.ostype')" in
    l26 | null | "") ;;
    *) warn "Template OS type isn't Linux (l26) - this stack expects Ubuntu/Debian." ;;
  esac
  # Boot disk = first disk in the boot order, else the first common disk slot
  boot=$(printf '%s' "$cfg" | jget '.data.boot' | sed -n 's/.*order=\([^,]*\).*/\1/p' | tr ';' ' ')
  for k in $boot scsi0 virtio0 sata0 ide0 scsi1 virtio1; do
    v=$(printf '%s' "$cfg" | jget ".data.$k")
    case "$v" in "" | null | *media=cdrom* | *cloudinit*) continue ;; *size=*)
      found=1
      TEMPLATE_DISK_IF=$k; break
      ;;
    esac
  done
  if [ "$found" -eq 0 ]; then
    warn "Couldn't find the template's boot disk; assuming scsi0."
    TEMPLATE_DISK_IF=scsi0
    TEMPLATE_DISK_GB=0; return 0
  fi
  size=$(printf '%s' "$v" | sed -nE 's/.*size=([0-9.]+)([KMGT]?).*/\1 \2/p')
  TEMPLATE_DISK_GB=$(echo "$size" | awk '{n=$1; u=$2
    if (u=="T") n*=1024; else if (u=="M") n/=1024; else if (u=="K") n/=1048576
    printf "%d", (n == int(n)) ? n : int(n) + 1}')
}

need_items() { # need_items "what" count  -> die if a detected list is empty
  [ "$2" -gt 0 ] || die "Proxmox returned no $1 on node $PVE_NODE - check permissions or re-run without the admin login."
}

# set_key FILE KEY VALUE - replace a top-level YAML key (keeps trailing comment;
# a flow-list value also drops the old block-list lines under the key)
set_key() {
  local f=$1 k=$2 v=$3 tmp
  tmp=$(mktemp)
  if grep -qE "^$k:" "$f"; then
    awk -v k="$k" -v v="$v" '
      skip && /^[[:space:]]+- / { next }
      { skip = 0 }
      index($0, k ":") == 1 {
        c = ""; i = index($0, " # "); if (i) c = "  " substr($0, i + 1)
        print k ": " v c
        skip = 1; next
      }
      { print }' "$f" >"$tmp"
  else
    cat "$f" >"$tmp"
    printf '%s: %s\n' "$k" "$v" >>"$tmp"
  fi
  cat "$tmp" >"$f"
  rm -f "$tmp"
}

backup() { [ -f "$1" ] && cp -p "$1" "$1.bak.$(date +%Y%m%d-%H%M%S)" && info "${DIM}backed up $(basename "$1")${RST}" || true; }

# =============================================================================
printf '%s\nProxmox → Kubernetes setup wizard%s\n' "$B" "$RST"
info "Generates Packer, Terraform and Ansible settings. Press Enter to accept [defaults]."
[ "$DRY_RUN" -eq 1 ] && warn "DRY RUN: files are printed, nothing is written, no tokens are created."

if [ -f "$ROOT/terraform/terraform.tfstate" ] && grep -q '"proxmox_virtual_environment_vm"' "$ROOT/terraform/terraform.tfstate" 2>/dev/null; then
  warn "Terraform already manages VMs. Changing names, IDs or IPs will DESTROY and recreate"
  warn "those VMs. Review 'terraform plan' carefully before applying."
fi

# ----------------------------------------------------------------- Proxmox
section "1. Proxmox access"
ask PVE_HOST "Proxmox host (IP or DNS name)" "192.168.5.250"
ask PVE_PORT "API port" "8006" v_pos
PVE_URL="https://$PVE_HOST:$PVE_PORT"
PVE_API="$PVE_URL/api2/json"
if ask_yn "Skip TLS verification (self-signed certificate)?" "y"; then
  PVE_INSECURE=true
  CURL_TLS=(-k)
else
  PVE_INSECURE=false
  CURL_TLS=()
fi

LOGGED_IN=0
if ask_yn "Log in with a Proxmox admin account to auto-detect settings and create API tokens?" "y"; then
  ask PVE_ADMIN "Admin user (with realm)" "root@pam"
  for _ in 1 2 3; do
    ask_secret PVE_ADMIN_PW "Password for $PVE_ADMIN (not saved)"
    if pve_login "$PVE_ADMIN" "$PVE_ADMIN_PW"; then
      LOGGED_IN=1
      ok "Logged in to $PVE_URL"; break
    fi
    warn "Login failed (wrong password, unreachable host, or 2FA enabled on this account)."
  done
  unset PVE_ADMIN_PW
  [ "$LOGGED_IN" -eq 1 ] || warn "Continuing without API access - you'll enter tokens and names manually."
fi

PVE_MAJOR=9
if [ "$LOGGED_IN" -eq 1 ]; then
  PVE_VERSION=$(pve GET /version | jget '.data.version')
  PVE_MAJOR=${PVE_VERSION%%.*}
  ok "Proxmox VE $PVE_VERSION"
fi

# ----------------------------------------------------------------- template source
section "2. VM template"
info "Every VM is cloned from a Proxmox template. Build a fresh Ubuntu 24.04 template"
info "with Packer, or reuse a template that already exists on Proxmox."
if ask_yn "Build a new Ubuntu template with Packer?" "y"; then BUILD_TEMPLATE=1; else BUILD_TEMPLATE=0; fi

# ----------------------------------------------------------------- node / storage
section "3. Node, storage and network bridge"
if [ "$LOGGED_IN" -eq 1 ]; then
  NODES=()
  while IFS= read -r n; do [ -n "$n" ] && NODES+=("$n"); done < <(pve GET /nodes | jget '.data[].node' | sort)
  [ "${#NODES[@]}" -gt 0 ] || die "No Proxmox nodes visible to $PVE_ADMIN"
  info "Nodes:"
  choose PVE_NODE "Node to place the VMs on" "${NODES[0]}" "${NODES[@]}"

  STATUS=$(pve GET "/nodes/$PVE_NODE/status")
  HOST_CPUS=$(printf '%s' "$STATUS" | jget '.data.cpuinfo.cpus')
  HOST_MEM_MB=$(($(printf '%s' "$STATUS" | jget '.data.memory.total') / 1048576))
  HOST_FREE_MB=$(($(printf '%s' "$STATUS" | jget '.data.memory.free') / 1048576))
  ok "$PVE_NODE: $HOST_CPUS CPUs, ${HOST_MEM_MB} MiB RAM (${HOST_FREE_MB} MiB free)"

  STORES=$(pve GET "/nodes/$PVE_NODE/storage")
  DISK_STORES=()
  ISO_STORES=()
  while IFS= read -r s; do [ -n "$s" ] && DISK_STORES+=("$s"); done < <(printf '%s' "$STORES" | jq -r '.data[] | select(.content|test("images")) | .storage' 2>/dev/null || printf '%s' "$STORES" | jget '.data[].storage')
  while IFS= read -r s; do [ -n "$s" ] && ISO_STORES+=("$s"); done < <(printf '%s' "$STORES" | jq -r '.data[] | select(.content|test("iso")) | .storage' 2>/dev/null || printf '%s' "$STORES" | jget '.data[].storage')
  need_items "VM disk storage" "${#DISK_STORES[@]}"
  info "Storage for VM disks:"
  choose DATASTORE "VM disk storage" "$(grep -m1 -x 'local-lvm' < <(printf '%s\n' "${DISK_STORES[@]}") || echo "${DISK_STORES[0]}")" "${DISK_STORES[@]}"
  [ "$BUILD_TEMPLATE" -eq 1 ] && need_items "ISO storage" "${#ISO_STORES[@]}"
  [ "$BUILD_TEMPLATE" -eq 1 ] && info "Storage holding ISO images:" && choose ISO_STORE "ISO storage" "$(grep -m1 -x 'local' < <(printf '%s\n' "${ISO_STORES[@]}") || echo "${ISO_STORES[0]}")" "${ISO_STORES[@]}"

  BRIDGES=()
  while IFS= read -r s; do [ -n "$s" ] && BRIDGES+=("$s"); done < <(pve GET "/nodes/$PVE_NODE/network?type=any_bridge" | jget '.data[].iface' | sort)
  need_items "network bridges" "${#BRIDGES[@]}"
  info "Network bridges:"
  choose BRIDGE "Bridge for the VMs" "$(grep -m1 -x 'vmbr0' < <(printf '%s\n' "${BRIDGES[@]}") || echo "${BRIDGES[0]}")" "${BRIDGES[@]}"

  USED_IDS=" $(pve GET '/cluster/resources?type=vm' | jget '.data[].vmid' | tr '\n' ' ') "
else
  ask PVE_NODE "Proxmox node name" "pve"
  ask DATASTORE "VM disk storage" "local-lvm"
  [ "$BUILD_TEMPLATE" -eq 1 ] && ask ISO_STORE "ISO storage" "local"
  ask BRIDGE "Bridge for the VMs" "vmbr0"
  USED_IDS=" "
  HOST_MEM_MB=0
  HOST_CPUS=0
fi
ask VLAN "VLAN tag (0 = none)" "0" v_nonneg

# ----------------------------------------------------------------- template
TEMPLATE_NODE=$PVE_NODE
TEMPLATE_DISK_IF="scsi0"
TEMPLATE_DISK_GB=0
TEMPLATE_NAME=""
if [ "$BUILD_TEMPLATE" -eq 1 ]; then
  section "4. New Ubuntu template (Packer)"
  ISO_DEFAULT="ubuntu-24.04.5-live-server-amd64.iso"
  if [ "$LOGGED_IN" -eq 1 ]; then
    ISOS=()
    while IFS= read -r s; do [ -n "$s" ] && ISOS+=("${s#*iso/}"); done < <(pve GET "/nodes/$PVE_NODE/storage/$ISO_STORE/content?content=iso" | jget '.data[].volid' | sort)
    if [ "${#ISOS[@]}" -gt 0 ]; then
      ISO_DEFAULT=$(printf '%s\n' "${ISOS[@]}" | grep -E '^ubuntu-24\.04.*live-server-amd64\.iso$' | sort -V | tail -1 || true)
      [ -n "$ISO_DEFAULT" ] || ISO_DEFAULT=${ISOS[0]}
      info "ISOs on $ISO_STORE:"
      choose ISO_NAME "Ubuntu Server 24.04 ISO" "$ISO_DEFAULT" "${ISOS[@]}"
    else
      warn "No ISOs found on $ISO_STORE. Upload the Ubuntu 24.04 live-server ISO before running Packer."
      ask ISO_NAME "ISO file name" "$ISO_DEFAULT"
    fi
  else
    ask ISO_NAME "ISO file name (on $ISO_STORE)" "$ISO_DEFAULT"
  fi

  ISO_CHECKSUM="none"
  ISO_VER=$(printf '%s' "$ISO_NAME" | sed -nE 's/^ubuntu-([0-9]+\.[0-9]+(\.[0-9]+)?)-.*/\1/p')
  if [ -n "$ISO_VER" ]; then
    SUM=$(curl -fsSL --max-time 20 "https://releases.ubuntu.com/$ISO_VER/SHA256SUMS" 2>/dev/null |
      awk -v f="*$ISO_NAME" '$2 == f {print $1}' || true)
    if [ ${#SUM} -eq 64 ]; then
      ISO_CHECKSUM="sha256:$SUM"
      ok "Official checksum found for $ISO_NAME"
    else warn "Couldn't fetch the official checksum; Packer will skip ISO verification."; fi
  fi

  ask TEMPLATE_ID "Template VM ID" "9000" v_vmid
  if [[ $USED_IDS == *" $TEMPLATE_ID "* ]]; then
    info "${DIM}VM $TEMPLATE_ID already exists - fine if it's the template you built before.${RST}"
  fi
  ask TEMPLATE_NAME "Template name" "ubuntu-2404-template" v_name
  TEMPLATE_DISK_GB=20 # Packer default disk_size
else
  section "4. Existing template"
  info "The template must be Ubuntu/Debian with cloud-init and qemu-guest-agent installed"
  info "(e.g. an Ubuntu 24.04 cloud image). Ansible configures it with apt."
  if [ "$LOGGED_IN" -eq 1 ]; then
    TPL_LIST=$(pve GET '/cluster/resources?type=vm' | list_templates)
    if [ -n "$TPL_LIST" ]; then
      info "Templates on this cluster:"
      printf '%s\n' "$TPL_LIST" | while IFS='|' read -r t_id t_name t_node; do
        printf '    %s%-8s%s %-32s on %s\n' "$DIM" "$t_id" "$RST" "$t_name" "$t_node"
      done
      TPL_DEF=$(printf '%s\n' "$TPL_LIST" | awk -F'|' '$2 ~ /ubuntu/ {print $1; exit}')
      [ -n "$TPL_DEF" ] || TPL_DEF=$(printf '%s\n' "$TPL_LIST" | head -n1 | cut -d'|' -f1)
      while true; do
        loop_guard
        ask TPL_PICK "Template to clone (ID or name)" "$TPL_DEF"
        MATCH=$(printf '%s\n' "$TPL_LIST" | awk -F'|' -v p="$TPL_PICK" '$1 == p || $2 == p')
        N_MATCH=$(printf '%s' "$MATCH" | grep -c . || true)
        [ "$N_MATCH" -eq 1 ] && break
        if [ "$N_MATCH" -eq 0 ]; then
          warn "No template with ID or name '$TPL_PICK'."
        else warn "Several templates are named '$TPL_PICK' - enter its ID instead."; fi
      done
      IFS='|' read -r TEMPLATE_ID TEMPLATE_NAME TEMPLATE_NODE <<<"$MATCH"
    else
      warn "No templates found on the cluster (a VM becomes one via 'Convert to template')."
      ask TEMPLATE_ID "Template VM ID" "9000" v_vmid
      ask TEMPLATE_NODE "Node that holds it" "$PVE_NODE"
    fi
    inspect_template "$TEMPLATE_NODE" "$TEMPLATE_ID"
  else
    info "Without the admin login only an ID can be used (names are looked up through the API)."
    ask TEMPLATE_ID "Template VM ID" "9000" v_vmid
    ask TEMPLATE_NODE "Node that holds the template" "$PVE_NODE"
    ask TEMPLATE_DISK_IF "Template boot disk (scsi0, virtio0, sata0...)" "scsi0" v_diskif
    ask TEMPLATE_DISK_GB "Template boot disk size in GiB (VM disks can't be smaller)" "20" v_disk
  fi
  ok "Using template $TEMPLATE_ID${TEMPLATE_NAME:+ ($TEMPLATE_NAME)} on $TEMPLATE_NODE, boot disk $TEMPLATE_DISK_IF ${TEMPLATE_DISK_GB} GiB"
  if [ "$TEMPLATE_NODE" != "$PVE_NODE" ]; then
    warn "Template is on $TEMPLATE_NODE but VMs go to $PVE_NODE: cloning across nodes needs the template on shared storage."
  fi
fi
MIN_DISK_GB=$TEMPLATE_DISK_GB
[ "$MIN_DISK_GB" -ge 8 ] || MIN_DISK_GB=8

# ----------------------------------------------------------------- topology
section "5. Cluster topology"
info "Roles: control planes run the API + etcd; workers run workloads; load balancers"
info "run HAProxy + keepalived for the API VIP. With 0 load balancers they run on the"
info "control planes. With 0 workers the control planes also run workloads."
ask N_CP "Number of control planes (odd: 1, 3, 5)" "3" v_odd
ask N_WK "Number of workers" "0" v_nonneg
ask N_LB "Number of dedicated load balancers (0 = run on control planes, else 2+)" "0" v_nonneg
if [ "$N_LB" -eq 1 ]; then warn "A single load balancer is a single point of failure; 2 is recommended."; fi
TOTAL=$((N_CP + N_WK + N_LB))
ok "$TOTAL VMs: $N_CP control plane(s), $N_WK worker(s), $N_LB load balancer(s)"

section "6. VM sizing"
if [ "${HOST_MEM_MB:-0}" -gt 0 ]; then info "Host $PVE_NODE has $HOST_CPUS CPUs and ${HOST_MEM_MB} MiB RAM."; fi
info "kubeadm needs at least 2 vCPU and ~1700 MiB visible RAM on Kubernetes nodes."
CP_MEM_DEF=4096
[ "${HOST_MEM_MB:-0}" -gt 0 ] && [ "$HOST_MEM_MB" -lt 16384 ] && CP_MEM_DEF=2048
ask CP_CORES "Control plane: vCPUs" "2" v_cores
ask CP_MEM "Control plane: memory MiB" "$CP_MEM_DEF" v_mem
ask CP_DISK "Control plane: disk GiB" "$(dmax 40 "$MIN_DISK_GB")" v_disk
if [ "$N_WK" -gt 0 ]; then
  ask WK_CORES "Worker: vCPUs" "2" v_cores
  ask WK_MEM "Worker: memory MiB" "4096" v_mem
  ask WK_DISK "Worker: disk GiB" "$(dmax 60 "$MIN_DISK_GB")" v_disk
fi
if [ "$N_LB" -gt 0 ]; then
  ask LB_CORES "Load balancer: vCPUs" "1" v_cores
  ask LB_MEM "Load balancer: memory MiB" "1024" v_mem
  ask LB_DISK "Load balancer: disk GiB" "$(dmax 10 "$MIN_DISK_GB")" v_disk
fi
[ "$CP_MEM" -lt 1900 ] && warn "Control planes under ~1900 MiB may fail kubeadm's 1700 MiB preflight check."
[ "$CP_CORES" -lt 2 ] && warn "kubeadm requires 2 vCPUs on control planes."

TOTAL_MEM=$((N_CP * CP_MEM + N_WK * ${WK_MEM:-0} + N_LB * ${LB_MEM:-0}))
if [ "${HOST_MEM_MB:-0}" -gt 0 ]; then
  if [ "$TOTAL_MEM" -gt $((HOST_MEM_MB * 90 / 100)) ]; then
    warn "VMs total ${TOTAL_MEM} MiB vs host ${HOST_MEM_MB} MiB - the host will rely on swap/KSM."
    ask_yn "Continue anyway?" "n" || die "Aborted - reduce counts or memory and re-run."
  else
    ok "VMs total ${TOTAL_MEM} MiB of ${HOST_MEM_MB} MiB host RAM"
  fi
fi

section "7. Names and VM IDs"
CP_PREFIX_DEF="k8s-cp"
[ "$N_WK" -eq 0 ] && [ "$N_LB" -eq 0 ] && CP_PREFIX_DEF="k8s-node"
ask CP_PREFIX "Control plane name prefix" "$CP_PREFIX_DEF" v_name
[ "$N_WK" -gt 0 ] && ask WK_PREFIX "Worker name prefix" "k8s-wk" v_name
[ "$N_LB" -gt 0 ] && ask LB_PREFIX "Load balancer name prefix" "k8s-lb" v_name
while true; do
  loop_guard
  ask VMID_START "First VM ID (consecutive IDs are used)" "701" v_vmid
  CLASH=""
  for ((i = 0; i < TOTAL; i++)); do
    id=$((VMID_START + i))
    if [[ $USED_IDS == *" $id "* ]]; then CLASH="$CLASH $id"; fi
  done
  [ -z "$CLASH" ] && break
  warn "VM ID(s) already in use on Proxmox:$CLASH"
  ask_yn "Use them anyway (only if Terraform already manages these VMs)?" "n" && break
done

# ----------------------------------------------------------------- network
section "8. Network"
ask GATEWAY "Gateway for the VMs" "192.168.5.250" v_ip
ask PREFIX "Subnet prefix length" "24" v_prefix
NODE_CIDR="$(network_of "$GATEWAY" "$PREFIX")/$PREFIX"
info "VM subnet: $NODE_CIDR"
ask DNS "DNS servers (comma-separated)" "$GATEWAY,1.1.1.1" v_ips
info "Use static IPs outside any DHCP range on this network."
while true; do
  loop_guard
  ask VIP "Kubernetes API virtual IP (keepalived)" "192.168.5.241" v_ip
  in_subnet "$VIP" "$GATEWAY" "$PREFIX" && break
  warn "$VIP is not in $NODE_CIDR."
done
DEF_FIRST=$(int2ip $(($(ip2int "$VIP") + 1)))
while true; do
  loop_guard
  ask FIRST_IP "First VM IP (the rest are consecutive)" "$DEF_FIRST" v_ip
  LAST_IP=$(int2ip $(($(ip2int "$FIRST_IP") + TOTAL - 1)))
  BAD=""
  for ((i = 0; i < TOTAL; i++)); do
    ip=$(int2ip $(($(ip2int "$FIRST_IP") + i)))
    in_subnet "$ip" "$GATEWAY" "$PREFIX" || BAD="$BAD $ip(outside subnet)"
    [ "$ip" = "$GATEWAY" ] && BAD="$BAD $ip(gateway)"
    [ "$ip" = "$VIP" ] && BAD="$BAD $ip(VIP)"
    [ $(($(ip2int "$ip") & 255)) -eq 255 ] && BAD="$BAD $ip(broadcast)"
  done
  [ -z "$BAD" ] && {
    ok "VM IPs: $FIRST_IP - $LAST_IP"; break
  }
  warn "Bad IP range:$BAD"
done
ask ADMIN_CIDRS "Networks allowed to SSH / reach the API (comma-separated CIDRs)" "192.168.0.0/16" v_cidrs

# ----------------------------------------------------------------- SSH
section "9. SSH access"
ask SSH_USER "VM admin username" "ubuntu" v_name
# The tilde stays literal on purpose: it is expanded when the file is read
# shellcheck disable=SC2088
DEF_PUB="~/.ssh/id_ed25519.pub"
# shellcheck disable=SC2088
[ -f "$HOME/.ssh/id_ed25519.pub" ] || DEF_PUB="~/.ssh/id_rsa.pub"
ask SSH_PUB "SSH public key file" "$DEF_PUB" v_pubkey
SSH_PUB_KEY=$(head -n1 "${SSH_PUB/#\~/$HOME}")
SSH_PRIV_DEF=${SSH_PUB%.pub}
ask SSH_PRIV "Matching private key (used by Ansible)" "$SSH_PRIV_DEF"

# ----------------------------------------------------------------- NFS
section "10. NFS storage (default StorageClass)"
ask NFS_SERVER "NFS server IP/hostname" "192.168.1.250"
ask NFS_SHARE "NFS export path" "/sdata/nfs" v_path
info "${DIM}The export must allow the VMs' source IPs (or the host's IP if VMs are NAT'd) with no_root_squash.${RST}"

# ----------------------------------------------------------------- Packer host
PACKER_ON_HOST=0
PKR_BIND=""
PKR_API_URL=""
if [ "$BUILD_TEMPLATE" -eq 1 ]; then
  section "11. Where Packer runs"
  info "Packer serves the Ubuntu autoinstall config over HTTP; the build VM must reach it."
  if ask_yn "Run Packer on the Proxmox host itself?" "y"; then
    PKR_API_URL="https://127.0.0.1:$PVE_PORT/api2/json"
    PKR_BIND_DEF=$PVE_HOST
    v_ip "$PVE_HOST" 2>/dev/null || PKR_BIND_DEF=$GATEWAY
    PACKER_ON_HOST=1
  else
    PKR_API_URL="$PVE_API"
    PKR_BIND_DEF=$(local_ip_towards "$PVE_HOST" || true)
    PKR_BIND_DEF=${PKR_BIND_DEF:-0.0.0.0}
    PACKER_ON_HOST=0
  fi
  ask PKR_BIND "IP of the Packer machine, reachable from VMs on $BRIDGE" "$PKR_BIND_DEF" v_ip
fi
ask TIMEZONE "Timezone" "Etc/UTC"

# ----------------------------------------------------------------- tokens
section "12. API tokens"
if [ "$PVE_MAJOR" -ge 9 ]; then AGENT_PRIVS="VM.GuestAgent.Audit VM.GuestAgent.Unrestricted"; else AGENT_PRIVS="VM.Monitor"; fi
PACKER_PRIVS="Datastore.Allocate Datastore.AllocateSpace Datastore.AllocateTemplate Datastore.Audit Sys.Audit Sys.Console Sys.Modify SDN.Use VM.Allocate VM.Audit VM.Clone VM.Config.CDROM VM.Config.CPU VM.Config.Cloudinit VM.Config.Disk VM.Config.HWType VM.Config.Memory VM.Config.Network VM.Config.Options VM.Console VM.PowerMgmt $AGENT_PRIVS"
TF_PRIVS="Datastore.Allocate Datastore.AllocateSpace Datastore.AllocateTemplate Datastore.Audit Pool.Allocate SDN.Use Sys.Audit Sys.Console Sys.Modify VM.Allocate VM.Audit VM.Clone VM.Config.CDROM VM.Config.CPU VM.Config.Cloudinit VM.Config.Disk VM.Config.HWType VM.Config.Memory VM.Config.Network VM.Config.Options VM.Console VM.Migrate VM.PowerMgmt ${AGENT_PRIVS%% *}"

PKR_TOKEN_ID="packer@pve!packer"
TF_TOKEN_ID="terraform@pve!terraform"
PKR_TOKEN=""
TF_TOKEN=""
TOKEN_LIST=$TF_TOKEN_ID
[ "$BUILD_TEMPLATE" -eq 1 ] && TOKEN_LIST="$PKR_TOKEN_ID and $TF_TOKEN_ID"
if [ "$LOGGED_IN" -eq 1 ] && [ "$DRY_RUN" -eq 0 ] &&
  ask_yn "Create/refresh token(s) $TOKEN_LIST? (old ones with these names stop working)" "y"; then
  if [ "$BUILD_TEMPLATE" -eq 1 ]; then
    PKR_TOKEN=$(ensure_token packer@pve PackerBuilder "${PACKER_PRIVS// /,}" packer) || die "Creating the Packer token failed."
    ok "Created $PKR_TOKEN_ID (role PackerBuilder on /)"
  fi
  TF_TOKEN=$(ensure_token terraform@pve TerraformProv "${TF_PRIVS// /,}" terraform) || die "Creating the Terraform token failed."
  ok "Created $TF_TOKEN_ID (role TerraformProv on /)"
elif [ "$DRY_RUN" -eq 1 ]; then
  PKR_TOKEN="<dry-run-packer-secret>"
  TF_TOKEN="<dry-run-terraform-secret>"
  info "${DIM}Dry run: token creation skipped.${RST}"
else
  info "Enter existing API tokens (Datacenter → Permissions → API Tokens, privilege separation off)."
  if [ "$BUILD_TEMPLATE" -eq 1 ]; then
    ask PKR_TOKEN_ID "Packer token ID" "$PKR_TOKEN_ID"
    ask_secret PKR_TOKEN "Packer token secret"
  fi
  ask TF_TOKEN_ID "Terraform token ID" "$TF_TOKEN_ID"
  ask_secret TF_TOKEN "Terraform token secret"
fi

BUILD_PW=""
BUILD_HASH=""
if [ "$BUILD_TEMPLATE" -eq 1 ]; then
  BUILD_PW=$(rand_pw)
  [ ${#BUILD_PW} -ge 16 ] || die "Couldn't generate a random password from /dev/urandom."
  BUILD_HASH=$(sha512_hash "$BUILD_PW") || {
    case "$OS_FAMILY" in
      macos) die "Can't create a SHA-512 password hash (macOS LibreSSL can't). Fix: brew install openssl@3" ;;
      *) die "Can't create a SHA-512 password hash. Fix: $(install_hint openssl)" ;;
    esac
  }
fi

# ----------------------------------------------------------------- build VM list
VM_LINES=""
idx=0
add_vms() { # role prefix count cores mem disk
  local role=$1 prefix=$2 count=$3 cores=$4 mem=$5 disk=$6 n name id ip
  for ((n = 1; n <= count; n++)); do
    name=$(printf '%s-%02d' "$prefix" "$n")
    id=$((VMID_START + idx))
    ip=$(int2ip $(($(ip2int "$FIRST_IP") + idx)))
    VM_LINES="$VM_LINES  $(printf '%-*s' 18 "\"$name\"") = { vm_id = $id, role = $(printf '%-16s' "\"$role\",") node = \"$PVE_NODE\", ip = \"$ip\", cores = $cores, memory = $mem, disk = $disk }"$'\n'
    SUMMARY="$SUMMARY$(printf '    %-14s %-6s %-15s %-14s %s vCPU / %s MiB / %s GiB' "$name" "$id" "$ip" "$role" "$cores" "$mem" "$disk")"$'\n'
    idx=$((idx + 1))
  done
}
SUMMARY=""
[ "$N_LB" -gt 0 ] && add_vms loadbalancer "$LB_PREFIX" "$N_LB" "$LB_CORES" "$LB_MEM" "$LB_DISK"
add_vms control_plane "$CP_PREFIX" "$N_CP" "$CP_CORES" "$CP_MEM" "$CP_DISK"
[ "$N_WK" -gt 0 ] && add_vms worker "$WK_PREFIX" "$N_WK" "$WK_CORES" "$WK_MEM" "$WK_DISK"

API_LB_PORT=8443
[ "$N_LB" -gt 0 ] && API_LB_PORT=6443
DNS_HCL="[$(printf '"%s", ' ${DNS//,/ } | sed 's/, $//')]"
ADMIN_YAML="[$(printf '"%s", ' ${ADMIN_CIDRS//,/ } | sed 's/, $//')]"
VLAN_PKR=""
[ "$VLAN" -gt 0 ] && VLAN_PKR=$VLAN
VLAN_TF="null"
[ "$VLAN" -gt 0 ] && VLAN_TF=$VLAN

# ----------------------------------------------------------------- render files
PKR_CONTENT=""
[ "$BUILD_TEMPLATE" -eq 1 ] && PKR_CONTENT=$(cat <<EOF
# Generated by setup.sh on $(date '+%F %T'). Re-run ./setup.sh to change.
proxmox_url          = "$PKR_API_URL"
proxmox_token_id     = "$PKR_TOKEN_ID"
proxmox_token_secret = "$PKR_TOKEN"
proxmox_insecure     = $PVE_INSECURE
proxmox_node         = "$PVE_NODE"

template_vm_id = $TEMPLATE_ID
template_name  = "$TEMPLATE_NAME"

iso_file         = "$ISO_STORE:iso/$ISO_NAME"
iso_checksum     = "$ISO_CHECKSUM"
iso_storage_pool = "$ISO_STORE"

vm_storage_pool   = "$DATASTORE"
bridge            = "$BRIDGE"
vlan_tag          = "$VLAN_PKR"
http_bind_address = "$PKR_BIND"

ssh_username      = "$SSH_USER"
ssh_password      = "$BUILD_PW" # build-only; Ansible hardening locks it
ssh_password_hash = "$BUILD_HASH"
ssh_public_key    = "$SSH_PUB_KEY"
timezone          = "$TIMEZONE"
EOF
)

TF_CONTENT=$(cat <<EOF
# Generated by setup.sh on $(date '+%F %T'). Re-run ./setup.sh to change.
proxmox_endpoint  = "$PVE_URL/"
proxmox_api_token = "$TF_TOKEN_ID=$TF_TOKEN"
proxmox_insecure  = $PVE_INSECURE

template_vm_id = $TEMPLATE_ID
template_node  = "$TEMPLATE_NODE"
disk_interface = "$TEMPLATE_DISK_IF" # template's boot disk slot - resized in place
datastore      = "$DATASTORE"
bridge         = "$BRIDGE"
vlan_id        = $VLAN_TF

gateway     = "$GATEWAY"
cidr_prefix = $PREFIX
dns_servers = $DNS_HCL

ssh_username         = "$SSH_USER"
ssh_public_keys      = ["$SSH_PUB_KEY"]
ssh_private_key_file = "$SSH_PRIV"

# $N_CP control plane(s), $N_WK worker(s), $N_LB load balancer(s).
# API VIP $VIP:$API_LB_PORT (ansible/inventory/group_vars/all.yml)
vms = {
$VM_LINES}
EOF
)

# ----------------------------------------------------------------- confirm
section "Summary"
info "Proxmox:   $PVE_URL  node=$PVE_NODE  disks=$DATASTORE  bridge=$BRIDGE"
if [ "$BUILD_TEMPLATE" -eq 1 ]; then
  info "Template:  NEW $TEMPLATE_ID ($TEMPLATE_NAME), Packer builds it from $ISO_STORE:iso/$ISO_NAME"
else
  info "Template:  existing $TEMPLATE_ID${TEMPLATE_NAME:+ ($TEMPLATE_NAME)} on $TEMPLATE_NODE, boot disk $TEMPLATE_DISK_IF (Packer skipped)"
fi
info "API VIP:   $VIP:$API_LB_PORT  (HAProxy on $([ "$N_LB" -gt 0 ] && echo "dedicated LBs" || echo "control planes"))"
info "Network:   $NODE_CIDR  gw=$GATEWAY  dns=$DNS"
info "NFS:       $NFS_SERVER:$NFS_SHARE"
info "VMs:"
printf '%s' "$SUMMARY"

if [ "$DRY_RUN" -eq 1 ]; then
  if [ "$BUILD_TEMPLATE" -eq 1 ]; then
    section "packer/credentials.auto.pkrvars.hcl"
    printf '%s\n' "$PKR_CONTENT"
  fi
  section "terraform/terraform.tfvars"
  printf '%s\n' "$TF_CONTENT"
  section "group_vars/all.yml keys"
  printf '  node_cidr: %s\n  admin_cidrs: %s\n  api_vip: %s\n  api_lb_port: %s\n  nfs_server: %s\n  nfs_share: %s\n  timezone: %s\n' \
    "$NODE_CIDR" "$ADMIN_YAML" "$VIP" "$API_LB_PORT" "$NFS_SERVER" "$NFS_SHARE" "$TIMEZONE"
  echo
  ok "Dry run complete - nothing written."
  exit 0
fi

echo
ask_yn "Write these settings?" "y" || die "Aborted - nothing written."

# ----------------------------------------------------------------- write
section "Writing files"
umask 077
if [ "$BUILD_TEMPLATE" -eq 1 ]; then
  backup "$PKR_FILE"
  printf '%s\n' "$PKR_CONTENT" >"$PKR_FILE"
  chmod 600 "$PKR_FILE"
  ok "packer/credentials.auto.pkrvars.hcl"
else
  info "${DIM}packer/credentials.auto.pkrvars.hcl left unchanged (using an existing template)${RST}"
fi
backup "$TF_FILE"
printf '%s\n' "$TF_CONTENT" >"$TF_FILE"
chmod 600 "$TF_FILE"
ok "terraform/terraform.tfvars"
backup "$GV_FILE"
set_key "$GV_FILE" node_cidr "$NODE_CIDR"
set_key "$GV_FILE" admin_cidrs "$ADMIN_YAML"
set_key "$GV_FILE" api_vip "$VIP"
set_key "$GV_FILE" api_lb_port "$API_LB_PORT"
set_key "$GV_FILE" nfs_server "$NFS_SERVER"
set_key "$GV_FILE" nfs_share "$NFS_SHARE"
set_key "$GV_FILE" timezone "$TIMEZONE"
ok "ansible/inventory/group_vars/all.yml (node_cidr, admin_cidrs, api_vip, api_lb_port, nfs_*, timezone)"

command -v terraform >/dev/null 2>&1 && terraform fmt "$TF_FILE" >/dev/null 2>&1 || true
if command -v terraform >/dev/null 2>&1 && [ -d "$ROOT/terraform/.terraform" ]; then
  (cd "$ROOT/terraform" && terraform validate -no-color >/dev/null 2>&1) && ok "terraform validate passed" || warn "terraform validate reported problems - run it in terraform/ to see them."
fi

# ----------------------------------------------------------------- next steps
section "Next steps"
if [ "$BUILD_TEMPLATE" -eq 0 ]; then
  info "1. Template: using existing VM $TEMPLATE_ID - nothing to build."
elif [ "$PACKER_ON_HOST" -eq 1 ]; then
  info "1. Build the template on the Proxmox host (skip if VM $TEMPLATE_ID already exists):"
  info "     scp -r packer root@$PVE_HOST:/root/proxmox-k8s-infra/"
  info "     ssh root@$PVE_HOST 'cd /root/proxmox-k8s-infra/packer && packer init . && packer build .'"
else
  info "1. Build the template (skip if VM $TEMPLATE_ID already exists):  make template"
fi
info "2. Create the VMs:              make infra      (review the plan before 'yes')"
info "3. Configure the cluster:       make cluster"
info "4. Use it:                      export KUBECONFIG=\$PWD/kubeconfig && kubectl get nodes"
echo
info "${DIM}Secrets are in the generated files (mode 600, git-ignored). Backups: *.bak.<timestamp>${RST}"
