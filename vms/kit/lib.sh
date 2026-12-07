# kubelab helper library — sourced by every setup / check / solve script.
# shellcheck shell=bash

export LAB=/lab
export KL_STATE=/var/lib/kubelab
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH
if [ -z "${KUBECONFIG:-}" ]; then
  if [ "$(id -u)" = 0 ] && [ -r /etc/kubernetes/admin.conf ]; then
    export KUBECONFIG=/etc/kubernetes/admin.conf
  elif [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG=$HOME/.kube/config
  fi
fi

_kl_fails=0
_kl_checks=0

# ---------- reporting ----------
pass() { _kl_checks=$((_kl_checks + 1)); printf '  \033[32m✔\033[0m %s\n' "$*"; }
fail() { _kl_checks=$((_kl_checks + 1)); _kl_fails=$((_kl_fails + 1)); printf '  \033[31m✘\033[0m %s\n' "$*"; }
info() { printf '  \033[36m·\033[0m %s\n' "$*"; }

# check "description" 'shell expression'  -> pass when the expression succeeds
check() {
  local desc=$1; shift
  if ( eval "$*" ) >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi
}

# check_not "description" 'shell expression' -> pass when the expression fails
check_not() {
  local desc=$1; shift
  if ( eval "$*" ) >/dev/null 2>&1; then fail "$desc"; else pass "$desc"; fi
}

# check_eq "description" "actual" "expected"
check_eq() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (got '${2}', want '${3}')"; fi
}

# check_match "description" "actual" 'regex'
check_match() {
  if [[ $2 =~ $3 ]]; then pass "$1"; else fail "$1 (got '${2}')"; fi
}

# eventually SECONDS 'shell expression' -> retry until true or timeout
eventually() {
  local t=$1; shift
  local end=$((SECONDS + t))
  while true; do
    if ( eval "$*" ) >/dev/null 2>&1; then return 0; fi
    [ $SECONDS -ge $end ] && return 1
    sleep 2
  done
}

kl_finish() {
  echo
  if [ "$_kl_fails" -eq 0 ]; then
    printf '\033[1;32mPASSED\033[0m — %d/%d checks\n' "$_kl_checks" "$_kl_checks"
    exit 0
  fi
  printf '\033[1;31mNOT YET\033[0m — %d of %d checks failing\n' "$_kl_fails" "$_kl_checks"
  exit 1
}

# ---------- setup helpers ----------
# lab_user — the interactive (non-root) user
lab_user() { cat "$KL_STATE/user" 2>/dev/null || echo "${SUDO_USER:-$USER}"; }
lab_home() { getent passwd "$(lab_user)" | cut -d: -f6; }

# as_user cmd... — run a command as the lab user
as_user() { sudo -u "$(lab_user)" -H bash -lc "$*"; }

# lab_file PATH [MODE] <<'EOF' ... EOF — write a file owned by the lab user
lab_file() {
  local p=$1 mode=${2:-0644}
  case "$p" in /*) ;; *) p="$LAB/$p" ;; esac
  mkdir -p "$(dirname "$p")"
  cat >"$p"
  chmod "$mode" "$p"
  chown -R "$(lab_user)": "$LAB" 2>/dev/null || true
  [[ $p == "$LAB"* ]] || chown "$(lab_user)": "$p"
}

# on_reset 'command' — register a cleanup command for the next reset
on_reset() {
  mkdir -p "$KL_STATE/cleanup.d"
  printf '%s\n' "$*" >>"$KL_STATE/cleanup.d/$(date +%s%N).sh"
}

# kl_mark_running -> remember the containers the exercise setup left running
# (called after every setup), so kl_resume can bring them back after a reboot.
kl_mark_running() {
  docker ps -q --no-trunc >"$KL_STATE/running.ids" 2>/dev/null || return 0
  on_reset 'rm -f /var/lib/kubelab/running.ids'
}

# kl_resume -> after the VM booted again: start the setup's containers that the
# shutdown stopped (those without a restart policy stay down otherwise).
kl_resume() {
  [ -s "$KL_STATE/running.ids" ] || return 0
  eventually 60 'docker info' || return 1
  local id n
  while read -r id; do
    [ -n "$id" ] || continue
    [ "$(docker inspect -f '{{.State.Running}}' "$id" 2>/dev/null)" = false ] || continue
    n=$(docker inspect -f '{{.Name}}' "$id" 2>/dev/null)
    docker start "$id" >/dev/null 2>&1 && echo "restarted ${n#/}" || echo "could not restart ${n#/}" >&2
  done <"$KL_STATE/running.ids"
  [ -s "$KL_STATE/resume-note" ] && echo "note: $(cat "$KL_STATE/resume-note")"
  return 0
}

# ---------- network namespace helpers ----------
# netns_new NAME... -> create namespaces with lo up; removed on reset
netns_new() {
  local n
  for n in "$@"; do
    ip netns add "$n"
    ip -n "$n" link set lo up
    on_reset "ip netns del $n 2>/dev/null"
  done
}
# netns_link NS1 IF1 NS2 IF2 -> connect two namespaces with a veth pair, both ends up
netns_link() {
  # build under temporary names: IF1/IF2 may match an interface on the VM itself
  local a="klv$RANDOM" b="klv$RANDOM"
  ip link add "$a" type veth peer name "$b"
  ip link set "$a" netns "$1" name "$2"
  ip link set "$b" netns "$3" name "$4"
  ip -n "$1" link set "$2" up
  ip -n "$3" link set "$4" up
}

# ---------- packet capture helpers ----------
# Keep in step with TsharkVersion in internal/lab/lab.go.
TSHARK_VERSION=4.2.2-1.1build3
# tshark_ready -> make sure tshark exists, also on VMs built before it joined provisioning.
# The VM's reset never touches /usr, so the install lasts.
tshark_ready() {
  command -v tshark >/dev/null && return 0
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq && apt-get install -y -qq "tshark=$TSHARK_VERSION" >/dev/null
}
# lan_up NS=ADDR/LEN... -> namespaces on one bridge (hub namespace kl-lan); any address is reachable
lan_up() {
  local h ns addr a b
  _kl_lan_ns=kl-lan
  ip netns add kl-lan && ip -n kl-lan link set lo up
  ip -n kl-lan link add br0 type bridge && ip -n kl-lan link set br0 up
  on_reset 'ip netns pids kl-lan | xargs -r kill 2>/dev/null; ip netns del kl-lan 2>/dev/null'
  for h in "$@"; do
    ns=${h%%=*}; addr=${h#*=}; a="klv$RANDOM"; b="klv$RANDOM"
    _kl_lan_ns="$_kl_lan_ns $ns"
    netns_new "$ns"
    ip netns exec "$ns" sysctl -qw net.ipv6.conf.all.disable_ipv6=1
    ip link add "$a" type veth peer name "$b"
    ip link set "$a" netns "$ns" name eth0
    ip link set "$b" netns kl-lan
    ip -n kl-lan link set "$b" master br0 up
    ip -n "$ns" addr add "$addr" dev eth0
    ip -n "$ns" link set eth0 up
    ip -n "$ns" route add default dev eth0
    on_reset "ip netns pids $ns | xargs -r kill 2>/dev/null"
  done
}
# cap_start FILE / cap_stop -> capture everything crossing the bridge; the file ends up owned by the lab user
cap_start() {
  ip netns exec kl-lan tcpdump -nn -U -s0 -i br0 -w "$1" >/dev/null 2>&1 </dev/null &
  _kl_cap_pid=$! _kl_cap_file=$1
  eventually 10 "[ -s '$1' ]"
}
cap_stop() {
  kill -INT "$_kl_cap_pid" 2>/dev/null
  wait "$_kl_cap_pid" 2>/dev/null
  chown "$(lab_user)": "$_kl_cap_file"
}
# lan_down -> stop everything running on the bridge and remove it; call after cap_stop
lan_down() {
  local n
  {
    for n in $(ip netns list | awk '{print $1}'); do
      case " $_kl_lan_ns " in *" $n "*) ip netns pids "$n" | xargs -r kill -9; ip netns del "$n" ;; esac
    done
    wait
  } 2>/dev/null
}

# ---------- FRR router helpers ----------
# Routers and hosts are FRR containers with no docker network; veth links join them.
# A restarted container loses its links, so labs must not restart routers.
FRR_IMAGE=quay.io/frrouting/frr:9.1.0
# frr_image -> make sure the image exists and survives resets, also on VMs built before
# the image joined images.txt
frr_image() {
  docker image inspect "$FRR_IMAGE" >/dev/null 2>&1 || docker pull -q "$FRR_IMAGE" >/dev/null || return 1
  local p=$KL_STATE/pristine
  grep -qxF "$FRR_IMAGE" "$p/image-refs.txt" && return 0
  docker image inspect -f '{{.Id}}' "$FRR_IMAGE" >>"$p/images.txt"
  echo "$FRR_IMAGE" >>"$p/image-refs.txt"
  LC_ALL=C sort -u -o "$p/images.txt" "$p/images.txt"
  LC_ALL=C sort -u -o "$p/image-refs.txt" "$p/image-refs.txt"
}
# frr_start NAME -> create one router container
frr_start() {
  docker run -d --name "$1" --hostname "$1" --network none --privileged \
    --restart no --entrypoint sh "$FRR_IMAGE" -c \
    "sed -i 's/^ospfd=no/ospfd=yes/;s/^bgpd=no/bgpd=yes/;s/^vrrpd=no/vrrpd=yes/;s/^ospf6d=no/ospf6d=yes/' /etc/frr/daemons; touch /etc/frr/vtysh.conf; exec /sbin/tini -- /usr/lib/frr/docker-start" >/dev/null
}
# frr_healthy NAME -> startup finished and every daemon is running
frr_healthy() {
  docker logs "$1" 2>&1 | awk '/all daemons up/{u=NR} /state -> down|Forked background/{d=NR} END{exit !(u>d)}' || return 1
  docker exec "$1" sh -c 'ps -o args | grep -q "[w]atchfrr\.sh" && exit 1; for d in zebra mgmtd bgpd ospfd ospf6d staticd vrrpd; do pidof $d >/dev/null || exit 1; done'
}
# frr_up NAME... -> start routers with ospfd, ospf6d, bgpd and vrrpd enabled and forwarding on.
# At boot watchfrr can restart the daemons and lose zebra for good, which leaves a router
# that accepts configuration and can't route. No links exist yet, so such a router is
# simply recreated.
frr_up() {
  local n round bad
  frr_image || return 1
  for n in "$@"; do frr_start "$n"; done
  for round in 1 2 3 4 5; do
    for n in "$@"; do eventually 30 "frr_healthy $n" || true; done
    sleep 5
    bad=
    for n in "$@"; do frr_healthy "$n" || bad="$bad $n"; done
    [ -z "$bad" ] && break
    echo "frr_up: recreating$bad (round $round)" >&2
    for n in $bad; do docker rm -f "$n" >/dev/null; frr_start "$n"; done
  done
  [ -z "$bad" ] || { echo "routers did not start:$bad" >&2; return 1; }
  for n in "$@"; do docker exec "$n" sysctl -qw net.ipv4.ip_forward=1 net.ipv6.conf.all.forwarding=1; done
}
# frr_link A IFA ADDR/LEN B IFB ADDR/LEN -> veth between two containers, addresses optional ("-")
frr_link() {
  local a="klv$RANDOM" b="klv$RANDOM" pa pb
  pa=$(docker inspect -f '{{.State.Pid}}' "$1"); pb=$(docker inspect -f '{{.State.Pid}}' "$4")
  ip link add "$a" type veth peer name "$b"
  ip link set "$a" netns "$pa" name "$2"
  ip link set "$b" netns "$pb" name "$5"
  [ "$3" != - ] && docker exec "$1" ip addr add "$3" dev "$2"
  [ "$6" != - ] && docker exec "$4" ip addr add "$6" dev "$5"
  docker exec "$1" ip link set "$2" up
  docker exec "$4" ip link set "$5" up
}
# frr_gw HOST GATEWAY -> give an end host its default route
frr_gw() { docker exec "$1" ip route replace default via "$2"; }
# frr_conf ROUTER <<EOF -> apply vtysh configuration from stdin ("configure terminal" is implied)
frr_conf() {
  local conf out rc i
  conf=$(cat)
  for i in 1 2 3 4 5; do
    out=$(printf '%s\n' "$conf" | docker exec -i "$1" sh -c 'cat >/tmp/kl.conf; vtysh -f /tmp/kl.conf' 2>&1); rc=$?
    if [ "$rc" = 0 ] && ! grep -qE '^% |failure|not running|Can.t' <<<"$out"; then return 0; fi
    echo "frr_conf $1 attempt $i failed (rc=$rc): $(grep -vE 'sending configuration|\] done|Waiting for children' <<<"$out" | head -5)" >&2
    sleep 1
  done
  return 1
}
# frr_json ROUTER 'show ... json' -> run a show command
frr_json() { docker exec "$1" vtysh -c "$2" 2>/dev/null; }
# frr_route ROUTER PREFIX -> "protocol interface next-hop" of the selected route, empty if none
frr_route() {
  frr_json "$1" "show ip route $2 json" | jq -r --arg p "$2" \
    '.[$p][]? | select(.selected==true) | "\(.protocol) \(.nexthops[0].interfaceName // "-") \(.nexthops[0].ip // "-")"' 2>/dev/null
}
# frr_ping NODE ADDRESS -> one reply within a second
frr_ping() { docker exec "$1" ping -c1 -W1 "$2" >/dev/null 2>&1; }
# frr_gw6, frr_route6, frr_ping6 -> the IPv6 versions of the above
frr_gw6() { docker exec "$1" ip -6 route replace default via "$2"; }
frr_route6() {
  frr_json "$1" "show ipv6 route $2 json" | jq -r --arg p "$2" \
    '.[$p][]? | select(.selected==true) | "\(.protocol) \(.nexthops[0].interfaceName // "-") \(.nexthops[0].ip // "-")"' 2>/dev/null
}
frr_ping6() { docker exec "$1" ping -6 -c1 -W1 "$2" >/dev/null 2>&1; }

# ---------- AWS emulator helper ----------
# moto_start -> run the emulator on 127.0.0.1:5000 and install an `aws` command
# that talks to it. The CLI runs in a container that can only see /lab.
# The emulator keeps everything in memory, so it records every request under
# $KL_STATE/moto and replays them when the container starts again (after the VM
# rebooted): the lab's tables, buckets and queues come back.
MOTO_BOOT='moto_server -H 127.0.0.1 -p 5000 & pid=$!
trap "kill \$pid" TERM INT
if [ -s /rec/requests.jsonl ]; then
  i=0
  until wget -qO- --post-data= http://127.0.0.1:5000/moto-api/recorder/replay-recording >/dev/null 2>&1 || [ $i -ge 60 ]; do
    i=$((i+1)); sleep 1
  done
fi
wait $pid'
moto_start() {
  docker rm -f kl-moto >/dev/null 2>&1 || true
  rm -rf "$KL_STATE/moto" && mkdir -p "$KL_STATE/moto"
  docker run -d --name kl-moto --network host --restart unless-stopped \
    -e MOTO_ENABLE_RECORDING=1 -e MOTO_RECORDER_FILEPATH=/rec/requests.jsonl -v "$KL_STATE/moto:/rec" \
    --entrypoint sh motoserver/moto:5.2.4 -c "$MOTO_BOOT" >/dev/null
  cat >/usr/local/bin/aws <<'WRAP'
#!/bin/bash
exec docker run --rm -i --network host \
  -e AWS_ENDPOINT_URL=http://127.0.0.1:5000 -e AWS_ACCESS_KEY_ID=test -e AWS_SECRET_ACCESS_KEY=test \
  -e AWS_DEFAULT_REGION=us-east-1 -e AWS_PAGER= -v /lab:/lab -w /lab amazon/aws-cli:2.39.0 "$@"
WRAP
  chmod 755 /usr/local/bin/aws
  on_reset 'rm -f /usr/local/bin/aws; rm -rf /var/lib/kubelab/moto'
  eventually 30 'curl -fsS -m 2 http://127.0.0.1:5000/moto-api/ >/dev/null'
}

# moto_start_iam -> the emulator with IAM enforced. The first three calls create the
# administrator, every later call needs valid credentials. The `aws` command reads its
# identities from /lab/.aws/credentials, where [default] is that administrator.
moto_start_iam() {
  local k s doc='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"*","Resource":"*"}]}'
  docker rm -f kl-moto >/dev/null 2>&1 || true
  # No replay here: the access keys IAM hands out are random, so replayed calls
  # would be signed with keys that no longer exist. kl_resume says so instead.
  docker run -d --name kl-moto --network host --restart unless-stopped -e INITIAL_NO_AUTH_ACTION_COUNT=3 \
    motoserver/moto:5.2.4 -H 127.0.0.1 -p 5000 >/dev/null
  echo "the IAM emulator starts empty after the VM restarted: start this exercise again to get its users and keys back" >"$KL_STATE/resume-note"
  on_reset 'rm -f /var/lib/kubelab/resume-note'
  cat >/usr/local/bin/aws <<'WRAP'
#!/bin/bash
exec docker run --rm -i --network host -e AWS_ENDPOINT_URL=http://127.0.0.1:5000 \
  -e AWS_ACCESS_KEY_ID -e AWS_SECRET_ACCESS_KEY -e AWS_SESSION_TOKEN -e AWS_PROFILE \
  -e AWS_SHARED_CREDENTIALS_FILE=/lab/.aws/credentials -e AWS_CONFIG_FILE=/lab/.aws/config \
  -e AWS_DEFAULT_REGION=us-east-1 -e AWS_PAGER= -v /lab:/lab -w /lab amazon/aws-cli:2.39.0 "$@"
WRAP
  chmod 755 /usr/local/bin/aws
  on_reset 'rm -f /usr/local/bin/aws'
  eventually 30 'curl -fsS -m 2 http://127.0.0.1:5000/moto-api/ >/dev/null' || return 1
  (
    export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test
    aws iam create-user --user-name lab-admin >/dev/null
    aws iam put-user-policy --user-name lab-admin --policy-name administrator --policy-document "$doc"
    aws iam create-access-key --user-name lab-admin --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text >"$KL_STATE/moto-admin"
  ) </dev/null || return 1
  read -r k s <"$KL_STATE/moto-admin"
  rm -f "$KL_STATE/moto-admin"
  [ -n "$k" ] && [ -n "$s" ] || return 1
  mkdir -p /lab/.aws
  printf '[default]\naws_access_key_id = %s\naws_secret_access_key = %s\n' "$k" "$s" >/lab/.aws/credentials
  chmod 600 /lab/.aws/credentials
  chown -R "$(lab_user)": /lab/.aws
}
# moto_user NAME... -> create IAM users and add a profile for each to /lab/.aws/credentials
moto_user() {
  local u k s
  for u in "$@"; do
    aws iam create-user --user-name "$u" >/dev/null </dev/null || return 1
    read -r k s < <(aws iam create-access-key --user-name "$u" \
      --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text </dev/null)
    [ -n "$k" ] && [ -n "$s" ] || return 1
    printf '[%s]\naws_access_key_id = %s\naws_secret_access_key = %s\n' "$u" "$k" "$s" >>/lab/.aws/credentials
  done
}
# moto_denied PROFILE AWS-ARGS... -> true only when IAM refused the call
moto_denied() {
  local p=$1; shift
  aws --profile "$p" "$@" 2>&1 | grep -qE 'AccessDenied|\(403\)'
}

# ---------- Terraform helpers ----------
# tf_start -> install a `terraform` command. It runs the pinned kl-terraform image,
# which installs providers only from a local mirror (no registry access), sees /lab
# and the Docker socket, and runs as the calling user so files stay theirs.
tf_start() {
  cat >/usr/local/bin/terraform <<'WRAP'
#!/bin/bash
# Lab Terraform: the kl-terraform image (providers from a local mirror). It sees /lab
# and the Docker socket; outside /lab it starts in /lab (use -chdir=...).
wd=$PWD
case "$wd/" in /lab/*) ;; *) wd=/lab ;; esac
envs=()
while IFS= read -r v; do envs+=(-e "$v"); done < <(compgen -e | grep -E '^(TF_|AWS_)' | grep -vx TF_CLI_CONFIG_FILE)
tty=()
[ -t 0 ] && [ -t 1 ] && tty=(-t)
exec docker run --rm -i "${tty[@]}" --network host --init \
  -u "$(id -u):$(id -g)" --group-add "$(stat -c %g /var/run/docker.sock)" \
  -e HOME=/tmp "${envs[@]}" \
  -v /lab:/lab -v /var/run/docker.sock:/var/run/docker.sock \
  -w "$wd" kl-terraform:1 "$@"
WRAP
  chmod 755 /usr/local/bin/terraform
  on_reset 'rm -f /usr/local/bin/terraform'
}
# tf_aws_start -> the Moto AWS emulator (moto_start) plus `terraform`, `tofu`, `terragrunt` and
# `conftest` commands from the kl-terraform-aws image (aws provider 6.72.0 in the mirror).
# Every AWS call goes to Moto: the wrappers always set AWS_ENDPOINT_URL to it, so a lab
# can never reach real AWS. Credentials default to Moto's dummies; set AWS_* to override.
# S3 Control puts the account id in front of the host, hence the extra hosts entry.
# Terragrunt's automatic provider cache lives in the container's HOME, which is gone after
# each run, so it's turned off: providers are installed into each unit's .terraform.
tf_aws_start() {
  moto_start || return 1
  local t
  for t in terraform tofu terragrunt conftest; do
    cat >"/usr/local/bin/$t" <<WRAP
#!/bin/bash
# Lab $t (kl-terraform-aws image). AWS calls go to the Moto emulator, never to real AWS.
wd=\$PWD
case "\$wd/" in /lab/*) ;; *) wd=/lab ;; esac
envs=(-e AWS_ENDPOINT_URL=http://localhost:5000 -e AWS_ACCESS_KEY_ID=\${AWS_ACCESS_KEY_ID:-test}
      -e AWS_SECRET_ACCESS_KEY=\${AWS_SECRET_ACCESS_KEY:-test} -e AWS_REGION=\${AWS_REGION:-us-east-1}
      -e TG_NO_AUTO_PROVIDER_CACHE_DIR=true)
while IFS= read -r v; do envs+=(-e "\$v"); done < <(compgen -e | grep -E '^(TF_|TG_|AWS_|PG)' | grep -vxE 'TF_CLI_CONFIG_FILE|AWS_ENDPOINT_URL|AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_REGION|TG_NO_AUTO_PROVIDER_CACHE_DIR')
tty=()
[ -t 0 ] && [ -t 1 ] && tty=(-t)
exec docker run --rm -i "\${tty[@]}" --network host --init --add-host 123456789012.localhost:127.0.0.1 \\
  -u "\$(id -u):\$(id -g)" --group-add "\$(stat -c %g /var/run/docker.sock)" \\
  -e HOME=/tmp "\${envs[@]}" \\
  -v /lab:/lab -v /var/run/docker.sock:/var/run/docker.sock \\
  -w "\$wd" --entrypoint $t kl-terraform-aws:1 "\$@"
WRAP
    chmod 755 "/usr/local/bin/$t"
    on_reset "rm -f /usr/local/bin/$t"
  done
}
# tf_s3_state BUCKET KEY -> a state file kept in S3 (Moto), for tf_has/tf_get/tf_addrs:
#   st=$(mktemp); tf_s3_state tf-state app.tfstate >"$st"; tf_has "$st" aws_vpc.main
tf_s3_state() { aws s3 cp "s3://$1/$2" - 2>/dev/null; }
# tf_as_user DIR CMD... -> run terraform as the lab user in DIR (for setups)
tf_as_user() { local d=$1; shift; sudo -u "$(lab_user)" -H bash -c 'cd "$1" && shift && terraform "$@"' _ "$d" "$@"; }
# Checks read the local state file directly (fast, and works before `init`).
# STATE is a state file or a directory holding terraform.tfstate.
_tf_state() { if [ -d "$1" ]; then echo "$1/terraform.tfstate"; else echo "$1"; fi; }
_TF_JQ='def inst: .resources[]? as $r | $r.instances[]? | {
    address: ((if $r.module then $r.module + "." else "" end)
      + (if $r.mode == "data" then "data." else "" end) + $r.type + "." + $r.name
      + (if has("index_key") then (if (.index_key | type) == "number" then "[\(.index_key)]" else "[\"\(.index_key)\"]" end) else "" end)),
    mode: $r.mode, attributes: .attributes };'
# tf_addrs STATE -> managed resource addresses in the state, sorted
tf_addrs() { jq -r "$_TF_JQ"' [inst | select(.mode == "managed") | .address] | sort | .[]' "$(_tf_state "$1")" 2>/dev/null; }
# tf_has STATE ADDRESS -> the state holds that resource instance
tf_has() { tf_addrs "$1" | grep -qxF "$2"; }
# tf_get STATE ADDRESS ATTR -> an attribute (strings raw, anything else as JSON)
tf_get() {
  jq -r --arg a "$2" --arg k "$3" "$_TF_JQ"' [inst | select(.address == $a)][0].attributes[$k]
    | if . == null then empty elif type == "string" then . else tojson end' "$(_tf_state "$1")" 2>/dev/null
}
# tf_output STATE NAME -> a root output (strings raw, anything else as JSON)
tf_output() {
  jq -r --arg n "$2" '.outputs[$n].value | if . == null then empty elif type == "string" then . else tojson end' "$(_tf_state "$1")" 2>/dev/null
}
# tf_clean DIR -> `terraform plan` in DIR proposes no changes (needs an initialized DIR)
tf_clean() { (cd "$1" && terraform plan -detailed-exitcode -lock=false -input=false -no-color) >/dev/null 2>&1; }

# ---------- Ansible helpers ----------
# ans_start [NODE...] -> install the ansible commands and start managed nodes.
# The commands run the pinned kl-ansible image as the calling user on the
# kl-ansible-net network, where nodes are reachable by name. Nodes are kl-node
# containers (Debian, sshd, python3, user `ansible` with passwordless sudo) that
# trust the key /lab/.ssh/ansible. /etc/ansible/ansible.cfg in the image sets
# remote_user=ansible, that key, and host_key_checking=False; a project's own
# ansible.cfg replaces those defaults entirely.
ANS_TOOLS="ansible ansible-playbook ansible-inventory ansible-vault ansible-galaxy ansible-doc ansible-config ansible-console ansible-lint"
ans_start() {
  local u g t
  u=$(lab_user); g=$(id -gn "$u")
  for t in kl-ansible:1 kl-node:1; do
    docker image inspect "$t" >/dev/null 2>&1 || { echo "ans_start: image $t is missing; rebuild the Docker environment (awesome_labs env rebuild docker)" >&2; return 1; }
  done
  docker network inspect kl-ansible-net >/dev/null 2>&1 || docker network create kl-ansible-net >/dev/null
  install -d -m 700 -o "$u" -g "$g" /lab/.ssh
  [ -f /lab/.ssh/ansible ] || ssh-keygen -q -t ed25519 -N '' -C ansible@lab -f /lab/.ssh/ansible
  chown "$u:$g" /lab/.ssh/ansible /lab/.ssh/ansible.pub; chmod 600 /lab/.ssh/ansible
  cat >/usr/local/bin/kl-ansible <<'WRAP'
#!/bin/bash
# Lab Ansible: runs the kl-ansible image on the kl-ansible-net network, where the
# managed nodes live. It sees /lab only; outside /lab it starts in /lab.
tool=$(basename "$0")
if [ "$tool" = kl-ansible ]; then tool=$1; shift; fi
wd=$PWD
case "$wd/" in /lab/*) ;; *) wd=/lab ;; esac
envs=()
while IFS= read -r v; do envs+=(-e "$v"); done < <(compgen -e | grep -E '^ANSIBLE_')
tty=()
[ -t 0 ] && [ -t 1 ] && tty=(-t)
exec docker run --rm -i "${tty[@]}" --network kl-ansible-net \
  -u "$(id -u):$(id -g)" -e HOME=/tmp "${envs[@]}" \
  -v /lab:/lab -w "$wd" kl-ansible:1 "$tool" "$@"
WRAP
  chmod 755 /usr/local/bin/kl-ansible
  for t in $ANS_TOOLS; do ln -sf kl-ansible "/usr/local/bin/$t"; done
  on_reset "cd /usr/local/bin && rm -f kl-ansible $ANS_TOOLS"
  for t in "$@"; do ans_node "$t"; done
}
# ans_node NAME [DOCKER-RUN-ARGS...] -> (re)start a managed node trusting /lab/.ssh/ansible
ans_node() {
  local n=$1; shift
  docker rm -f "$n" >/dev/null 2>&1 || true
  docker run -d --name "$n" --hostname "$n" --network kl-ansible-net --init --label kl-ansible=node "$@" kl-node:1 >/dev/null
  docker exec -i "$n" sh -c 'cat >/home/ansible/.ssh/authorized_keys && chown ansible: /home/ansible/.ssh/authorized_keys && chmod 600 /home/ansible/.ssh/authorized_keys' </lab/.ssh/ansible.pub
  eventually 20 "docker exec $n sh -c 'pgrep -x sshd >/dev/null'"
}
# ans_project DIR -> a project with the lab's standard ansible.cfg and an inventory
# of web1, web2 (group web) and db1 (group db)
ans_project() {
  lab_file "$1/ansible.cfg" <<'EOF'
[defaults]
inventory = inventory.ini
remote_user = ansible
private_key_file = /lab/.ssh/ansible
host_key_checking = False
interpreter_python = auto_silent
retry_files_enabled = False

[ssh_connection]
pipelining = True
EOF
  lab_file "$1/inventory.ini" <<'EOF'
[web]
web1
web2

[db]
db1
EOF
}
# ans_play DIR PLAYBOOK-ARGS... -> run ansible-playbook in DIR as the lab user (for setups)
ans_play() { local d=$1; shift; ans_as_user "$d" ansible-playbook "$@"; }
# ans_on NODE CMD... -> run a shell command on a node, as root
ans_on() { local n=$1; shift; docker exec "$n" sh -c "$*"; }
# ans_get NODE URL -> fetch URL from inside NODE (the nodes have no curl)
ans_get() { docker exec "$1" python3 -c 'import sys, urllib.request as u; sys.stdout.write(u.urlopen(sys.argv[1], timeout=3).read().decode())' "$2" 2>/dev/null; }
# ans_as_user DIR CMD... -> run a command as the lab user in DIR (for setups)
ans_as_user() { local d=$1; shift; sudo -u "$(lab_user)" -H env ANSIBLE_NOCOLOR=1 bash -c 'cd "$1" && shift && "$@"' _ "$d" "$@"; }
# ans_idempotent DIR PLAYBOOK-ARGS... -> re-running ansible-playbook in DIR as the
# lab user succeeds and reports no changes on any host
ans_idempotent() {
  local d=$1 out; shift
  out=$(ans_as_user "$d" ansible-playbook "$@" 2>&1) || return 1
  grep -q 'ok=' <<<"$out" && ! grep -Eq '(changed|failed|unreachable)=[1-9]' <<<"$out"
}

# ---------- data-science helper ----------
# ds_start -> install `dspy`, which runs Python with pandas and scikit-learn in /lab.
# The container can only see /lab and runs as the calling user.
ds_start() {
  cat >/usr/local/bin/dspy <<'WRAP'
#!/bin/bash
t=-i
[ -t 0 ] && [ -t 1 ] && t=-it
exec docker run --rm $t --user "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
  -v /lab:/lab -w /lab kl-datascience:1 python "$@"
WRAP
  chmod 755 /usr/local/bin/dspy
  on_reset 'rm -f /usr/local/bin/dspy'
}

# ---------- notebook helpers (modules with notebook: true) ----------
# A notebook exercise is graded on what its notebook does, not on files left in
# /lab: the check runs the notebook from top to bottom in a fresh kernel, on a
# scratch copy of /lab without the results it must write, and grades what it
# wrote there (and, for code to fix, calls its functions on hidden data).
NB_IMAGE=kl-jupyter:1
NB_OUT=

# nb_run NOTEBOOK [RESULT...] [<<'PY' test code PY]
#   Copies /lab to a scratch folder ($NB_OUT, mounted as /lab in the container),
#   removes RESULT... there, runs /lab/NOTEBOOK cell by cell, then the test code
#   from stdin (if any) in the same kernel, and prints what the test printed.
#   NB_HIDDEN="FILE..." (paths, e.g. "$KL_STATE/test.csv") are given to the test
#   code only, as /tmp/kl-hidden/<name>: the test code and these files are taken
#   out of reach before the notebook's first cell runs, so it can't read them.
#   Prints "NB_FAIL <why>" and returns 1 when a cell fails or times out, and
#   "NB_TESTFAIL <why>" (return 2) when the test code raises: your code ran but
#   broke on the check's data.
nb_run() {
  local nb=$1 f U
  shift
  rm -rf /tmp/kl-nb.* 2>/dev/null
  NB_OUT=$(mktemp -d /tmp/kl-nb.XXXXXX)
  cp -a "$LAB/." "$NB_OUT/" 2>/dev/null
  for f in "$@"; do rm -f "$NB_OUT/$f"; done
  [ -t 0 ] && : >"$NB_OUT/.kl-test.py" || cat >"$NB_OUT/.kl-test.py"
  if [ -n "${NB_HIDDEN:-}" ]; then
    mkdir -p "$NB_OUT/.kl-hidden"
    for f in $NB_HIDDEN; do cp "$f" "$NB_OUT/.kl-hidden/"; done
  fi
  U=$(lab_user)
  chown -R "$U": "$NB_OUT"
  if [ ! -s "$NB_OUT/$nb" ]; then echo "NB_FAIL /lab/$nb is missing: open the exercise's notebook (or start it again)"; return 1; fi
  timeout "${NB_TIMEOUT:-300}" docker run --rm -i --network none --memory 2560m \
    --user "$(id -u "$U"):$(id -g "$U")" -e HOME=/tmp -e MPLBACKEND=Agg -e PYTHONDONTWRITEBYTECODE=1 \
    -v "$NB_OUT":/lab -w /lab "$NB_IMAGE" python - "$nb" "${NB_CELL_TIMEOUT:-120}" 2>/dev/null <<'NBRUN'
import os, re, shutil, sys
import nbformat
from nbclient import NotebookClient
from nbclient.exceptions import CellExecutionError, CellTimeoutError

name, limit = sys.argv[1], int(sys.argv[2])
# the check's own code and data: kept in memory, gone before the notebook runs
test = open("/lab/.kl-test.py").read()
os.remove("/lab/.kl-test.py")
hidden = {}
if os.path.isdir("/lab/.kl-hidden"):
    for f in os.listdir("/lab/.kl-hidden"):
        hidden[f] = open("/lab/.kl-hidden/" + f, "rb").read()
    shutil.rmtree("/lab/.kl-hidden")
nb = nbformat.read("/lab/" + name, as_version=4)
client = NotebookClient(nb, timeout=limit, kernel_name="python3", resources={"metadata": {"path": "/lab"}})
plain = lambda s: re.sub(r"\x1b\[[0-9;]*m", "", s)

def printed(outputs):
    out = []
    for o in outputs:
        if o.get("output_type") == "stream" and o.get("name") == "stdout":  # not warnings
            out.append(o.get("text", ""))
        elif o.get("output_type") in ("execute_result", "display_data"):
            out.append(o.get("data", {}).get("text/plain", "") + "\n")
    return "".join(out)

with client.setup_kernel():
    n = 0
    for i, cell in enumerate(nb.cells):
        if cell.cell_type != "code":
            continue
        n += 1
        try:
            client.execute_cell(cell, i)
        except CellTimeoutError:
            print(f"NB_FAIL code cell {n} ran longer than {limit}s")
            sys.exit(1)
        except CellExecutionError as e:
            print(f"NB_FAIL code cell {n} raised {e.ename}: {plain(str(e.evalue)).strip()[:200]}")
            sys.exit(1)
    if hidden:
        os.makedirs("/tmp/kl-hidden", exist_ok=True)
        for f, data in hidden.items():
            open("/tmp/kl-hidden/" + f, "wb").write(data)
    if test.strip():
        cell = nbformat.v4.new_code_cell(test)
        nb.cells.append(cell)
        try:
            client.execute_cell(cell, len(nb.cells) - 1)
        except (CellExecutionError, CellTimeoutError) as e:
            print(f"NB_TESTFAIL {getattr(e, 'ename', 'a timeout')}: {plain(str(getattr(e, 'evalue', ''))).strip()[:200]}")
            sys.exit(2)
        sys.stdout.write(printed(cell.outputs))
NBRUN
  local rc=$?
  [ $rc -eq 124 ] && { echo "NB_FAIL the notebook took longer than ${NB_TIMEOUT:-300}s"; return 1; }
  return $rc
}

# nb_check NOTEBOOK [RESULT...] [<<'PY' test PY]
#   nb_run, reported as a check of its own ("your notebook runs from top to
#   bottom"); the test code's output is left in $NB_RESULT for further checks.
NB_RESULT=
nb_check() {
  local nb=$1 o
  o=$(mktemp)
  nb_run "$@" >"$o" # not in $(...): nb_run sets NB_OUT for nb_out
  NB_RESULT=$(cat "$o")
  rm -f "$o"
  if grep -q '^NB_FAIL ' <<<"$NB_RESULT"; then
    fail "/lab/$nb runs from top to bottom in a fresh kernel ($(sed -n 's/^NB_FAIL //p' <<<"$NB_RESULT" | head -1))"
    NB_RESULT=
    return 1
  fi
  pass "/lab/$nb runs from top to bottom in a fresh kernel"
  if grep -q '^NB_TESTFAIL ' <<<"$NB_RESULT"; then
    fail "your code works on the check's own data (it raised $(sed -n 's/^NB_TESTFAIL //p' <<<"$NB_RESULT" | head -1))"
    NB_RESULT=
    return 1
  fi
}

# nb_out FILE -> the path of FILE as the notebook wrote it during nb_check
nb_out() { echo "$NB_OUT/$1"; }

# nb_write NOTEBOOK <<'PY' ... PY -> write /lab/NOTEBOOK (for solve scripts): the
# Python on stdin, split into code cells at lines that are just "# %%"
nb_write() {
  docker run --rm -i --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$LAB":/lab "$NB_IMAGE" python -c '
import sys, nbformat
src = sys.stdin.read()
cells, cur = [], []
for line in src.splitlines():
    if line.strip() == "# %%":
        cells.append("\n".join(cur).strip("\n")); cur = []
    else:
        cur.append(line)
cells.append("\n".join(cur).strip("\n"))
nb = nbformat.v4.new_notebook()
nb.cells = [nbformat.v4.new_code_cell(c) for c in cells if c.strip()]
nb.metadata["kernelspec"] = {"display_name": "Python 3 (ipykernel)", "language": "python", "name": "python3"}
nbformat.write(nb, "/lab/" + sys.argv[1])
' "$1"
}

# ---------- Go helper ----------
# go_test <<'GO' ... GO -> run a hidden test file against the learner's /lab/*.go
go_test() {
  local d rc
  d=$(mktemp -d)
  cp /lab/*.go "$d"/ 2>/dev/null
  cat >"$d/zz_hidden_test.go"
  timeout 180 docker run --rm -v "$d:/src" -v kl-gocache:/root/.cache -w /src golang:1.24-alpine \
    sh -c 'go mod init lab >/dev/null 2>&1; go test ./...' 2>&1 | tail -15
  rc=${PIPESTATUS[0]}
  rm -rf "$d"
  return "$rc"
}

# py_test <<'PY' ... PY -> run hidden unittest code (ending in unittest.main()) with /lab on
# PYTHONPATH, from /lab; prints the end of the output when it fails
py_test() {
  local d rc out
  d=$(mktemp -d)
  cat >"$d/t.py"
  out=$(cd /lab && PYTHONPATH=/lab timeout 120 python3 -B "$d/t.py" 2>&1); rc=$?
  rm -rf "$d"
  [ "$rc" -ne 0 ] && printf '%s\n' "$out" | tail -20
  return "$rc"
}

# ---------- pull-request review helpers (programming: reviewing AI-written code) ----------
# The PR lives in the git repo /lab/repo: main holds the base and the PR branch adds one
# commit by code-assistant[bot], tagged `pr`. /lab/PR.md is its description, /lab/PR.diff
# `git diff main pr`. Findings in /lab/findings.txt cite lines of the PR version
# (`git show pr:FILE`), so they don't move while the learner edits the working tree.
PR_REPO=/lab/repo
_pr_git() { git -C "$PR_REPO" -c safe.directory='*' -c color.ui=never "$@"; }

# pr_base [MESSAGE] -> commit everything in /lab/repo as the base on main
pr_base() {
  git -c init.defaultBranch=main init -q "$PR_REPO"
  _pr_git add -A
  GIT_AUTHOR_DATE='2026-11-02T10:00:00Z' GIT_COMMITTER_DATE='2026-11-02T10:00:00Z' \
    _pr_git -c user.name='Dana Okafor' -c user.email=dana@lab.test commit -qm "${1:-Initial version}"
  chown -R "$(lab_user)": "$PR_REPO"
}

# pr_open BRANCH TITLE <<'MD' ... MD -> commit the working tree on BRANCH as the assistant,
# tag it `pr`, write /lab/PR.diff and /lab/PR.md (the title, then stdin as the description)
pr_open() {
  local br=$1 title=$2
  _pr_git checkout -qb "$br"
  _pr_git add -A
  GIT_AUTHOR_DATE='2026-11-20T15:42:00Z' GIT_COMMITTER_DATE='2026-11-20T15:42:00Z' \
    _pr_git -c user.name='code-assistant[bot]' -c user.email=assistant@lab.test commit -qm "$title"
  _pr_git tag pr
  _pr_git config user.name 'Lab Reviewer'
  _pr_git config user.email reviewer@lab.test
  _pr_git diff main pr >/lab/PR.diff
  { printf '# %s\n\nOpened by **code-assistant[bot]** · `%s` → `main` · 1 commit\n\n' "$title" "$br"; cat; } >/lab/PR.md
  chown -R "$(lab_user)": "$LAB"
}

# pr_line FILE 'TEXT' -> the line number(s) of TEXT (a fixed string) in the PR version of FILE
pr_line() { _pr_git show "pr:$1" 2>/dev/null | grep -nF -- "$2" | cut -d: -f1 | tr '\n' ' '; }

# pr_finding FILE LINE... -> true when a line of /lab/findings.txt starts with FILE:N, N being
# one of LINE... ("- " or "./" in front is fine)
pr_finding() {
  local f=$1 alt
  shift
  [ $# -gt 0 ] || return 1
  alt=$(IFS='|'; echo "$*")
  f=${f//./\\.}
  grep -qE "^[[:space:]]*([-*][[:space:]]*)?(\./)?$f:($alt)([^0-9]|\$)" /lab/findings.txt 2>/dev/null
}

# pr_findings_count -> how many FILE:LINE citations /lab/findings.txt holds (a review that
# cites every line finds nothing)
pr_findings_count() {
  local n
  n=$(grep -cE '^[[:space:]]*([-*][[:space:]]*)?[^[:space:]:]+:[0-9]+' /lab/findings.txt 2>/dev/null)
  echo "${n:-0}"
}

# pr_py_test <<'PY' ... PY -> hidden unittest code (ending in unittest.main()) run from a copy
# of /lab/repo with it on PYTHONPATH; prints the end of the output when it fails
pr_py_test() {
  local d rc out
  d=$(mktemp -d)
  cp -a "$PR_REPO" "$d/repo"
  cat >"$d/t.py"
  out=$(cd "$d/repo" && PYTHONPATH="$d/repo" timeout 120 python3 -B "$d/t.py" 2>&1); rc=$?
  rm -rf "$d"
  [ "$rc" -ne 0 ] && printf '%s\n' "$out" | tail -20
  return "$rc"
}

# pr_unittest [DIR] -> run a repo's own tests (python3 -m unittest discover -s tests) in a
# copy of DIR (default /lab/repo); prints the end of the output when they fail
pr_unittest() {
  local d rc out
  d=$(mktemp -d)
  cp -a "${1:-$PR_REPO}" "$d/repo"
  out=$(cd "$d/repo" && PYTHONPATH="$d/repo" timeout 120 python3 -B -m unittest discover -s tests 2>&1); rc=$?
  rm -rf "$d"
  [ "$rc" -ne 0 ] && printf '%s\n' "$out" | tail -20
  return "$rc"
}

# pr_mutant FILE <<'PY' ... PY -> true when the repo's own tests FAIL after FILE (relative to
# /lab/repo) is replaced by stdin: the learner's tests catch that planted bug
pr_mutant() {
  local d rc
  d=$(mktemp -d)
  cp -a "$PR_REPO" "$d/repo"
  cat >"$d/repo/$1"
  (cd "$d/repo" && PYTHONPATH="$d/repo" timeout 120 python3 -B -m unittest discover -s tests >/dev/null 2>&1); rc=$?
  rm -rf "$d"
  [ "$rc" -ne 0 ]
}

# go_start [NAME=VALUE...] -> a `go` command (golang:1.24-alpine, offline: GOPROXY=off unless
# a NAME=VALUE says otherwise) that runs as the calling user with /lab mounted, keeps its
# build cache in volume kl-gocache-lab and passes on GO* variables. No C compiler, so no -race.
go_start() {
  local defaults="" kv
  for kv in GOPROXY=off GOTOOLCHAIN=local "$@"; do defaults+=" -e $(printf '%q' "$kv")"; done
  docker volume create kl-gocache-lab >/dev/null
  docker run --rm -v kl-gocache-lab:/c alpine:3.22 chmod 1777 /c
  cat >/usr/local/bin/go <<WRAP
#!/bin/bash
# Lab Go: golang:1.24-alpine as you, seeing /lab. Outside /lab it starts in /lab.
wd=\$PWD
case "\$wd/" in /lab/*) ;; *) wd=/lab ;; esac
envs=()
while IFS= read -r v; do envs+=(-e "\$v"); done < <(compgen -e | grep -E '^GO' | grep -vxE 'GOCACHE|GOPATH|GOROOT')
tty=()
[ -t 0 ] && [ -t 1 ] && tty=(-t)
exec docker run --rm -i "\${tty[@]}" --network none -u "\$(id -u):\$(id -g)" -e HOME=/tmp \\
  -e GOCACHE=/gocache/build -e GOPATH=/gocache/u\$(id -u) $defaults "\${envs[@]}" \\
  -v kl-gocache-lab:/gocache -v /lab:/lab -w "\$wd" golang:1.24-alpine go "\$@"
WRAP
  chmod 755 /usr/local/bin/go
  on_reset 'rm -f /usr/local/bin/go'
}

# pr_go_test [PKGDIR] <<'GO' ... GO -> add a hidden test file to PKGDIR (default .) of a copy
# of /lab/repo (a Go module) and run `go test ./...` offline; prints the end of the output.
# GO_ENV adds `-e NAME=VALUE` options for docker run (e.g. a module proxy).
pr_go_test() {
  local d rc out
  d=$(mktemp -d)
  cp -a "$PR_REPO" "$d/repo"
  rm -rf "$d/repo/.git"
  cat >"$d/repo/${1:-.}/zz_hidden_test.go"
  # shellcheck disable=SC2086
  out=$(timeout 240 docker run --rm -v "$d/repo:/src" -v kl-gocache:/root/.cache -w /src \
    -e GOFLAGS=-mod=mod -e GOPROXY=off -e GOTOOLCHAIN=local ${GO_ENV:-} golang:1.24-alpine \
    go test -count=1 ./... 2>&1); rc=$?
  rm -rf "$d"
  if grep -qE '^(fatal error|panic:)' <<<"$out"; then
    # a crash: its reason, not the goroutine dump after it
    grep -E -m3 '^(fatal error|panic:)' <<<"$out"
    grep -E '^(FAIL|ok)[[:space:]]' <<<"$out" | tail -3
  else
    printf '%s\n' "$out" | tail -20
  fi
  return "$rc"
}

# ---------- AI engineering helpers (kl-llm: llama.cpp's server and small local models) ----------
LLM_IMAGE=kl-llm:1
LLM_SMALL=/models/qwen2.5-0.5b-instruct-q4_k_m.gguf
LLM_SMALL_Q8=/models/qwen2.5-0.5b-instruct-q8_0.gguf
LLM_BIG=/models/qwen2.5-1.5b-instruct-q4_k_m.gguf
LLM_EMBED=/models/bge-small-en-v1.5-q8_0.gguf
LITELLM_IMAGE=ghcr.io/berriai/litellm:v1.105.7

# llm_serve NAME PORT MODEL [llama-server options...] -> container NAME (image kl-llm:1)
# serving MODEL on 127.0.0.1:PORT; also reachable as NAME:8080 on Docker network kl-llm
llm_serve() {
  local n=$1 p=$2 m=$3
  shift 3
  docker network create kl-llm >/dev/null 2>&1 || true
  docker rm -f "$n" >/dev/null 2>&1
  docker run -d --name "$n" --network kl-llm -p "127.0.0.1:$p:8080" "$LLM_IMAGE" \
    -m "$m" --host 0.0.0.0 --port 8080 "$@" >/dev/null
}

# llm_wait PORT [SECONDS] -> wait until 127.0.0.1:PORT/health says 200 (the model is loaded)
llm_wait() {
  local i
  for i in $(seq $((${2:-60} * 2))); do
    [ "$(curl -s -o /dev/null -m 2 -w '%{http_code}' "127.0.0.1:$1/health")" = 200 ] && return 0
    sleep 0.5
  done
  return 1
}

# llm_props PORT [JQ] -> the server's /props (through a jq filter)
llm_props() { curl -s -m 5 "127.0.0.1:$1/props" | jq -r "${2:-.}" 2>/dev/null; }

# llm_slots_ctx PORT -> the context size of each slot, one per line (/slots)
llm_slots_ctx() { curl -s -m 5 "127.0.0.1:$1/slots" | jq -r '.[].n_ctx' 2>/dev/null; }

# llm_tokens PORT FILE -> how many tokens the model on PORT makes of FILE's text
llm_tokens() {
  jq -Rs '{content: .}' "$2" | curl -s -m 30 "127.0.0.1:$1/tokenize" -H 'Content-Type: application/json' -d @- |
    jq '.tokens | length' 2>/dev/null
}

# llm_ask PORT 'PROMPT' [MAX_TOKENS] -> the answer's text (temperature 0)
llm_ask() {
  jq -n --arg p "$2" --argjson m "${3:-64}" '{messages: [{role: "user", content: $p}], temperature: 0, max_tokens: $m}' |
    curl -s -m 120 "127.0.0.1:$1/v1/chat/completions" -H 'Content-Type: application/json' -d @- |
    jq -r '.choices[0].message.content // empty' 2>/dev/null
}

# llm_on_port PORT -> the name of the running container that publishes 127.0.0.1:PORT
llm_on_port() { docker ps --format '{{.Names}}	{{.Ports}}' | awk -F'\t' -v p="127.0.0.1:$1->" 'index($2, p) {print $1}'; }

# llm_model_of NAME -> the model file container NAME serves (the value after -m / --model)
llm_model_of() {
  docker inspect -f '{{json .Args}}' "$1" 2>/dev/null |
    jq -r '. as $a | [range(length) | select($a[.] == "-m" or $a[.] == "--model")] | first // empty | $a[. + 1]'
}

# flaky_app DIR [CODE] -> write DIR/app.py, an OpenAI-compatible upstream on port 8080 that
# answers every request with CODE (default 500) and logs it to DIR/hits.log. Run it with
# `python /data/app.py` in python:3.12-alpine with DIR mounted at /data (a Compose service).
flaky_app() {
  mkdir -p "$1"
  : >"$1/hits.log"
  chmod 666 "$1/hits.log"
  cat >"$1/app.py" <<'PYAPP'
import http.server, json, os, time
CODE = int(os.environ.get("CODE", "500"))
class H(http.server.BaseHTTPRequestHandler):
    def _any(self):
        n = int(self.headers.get("Content-Length", 0))
        self.rfile.read(n)
        with open("/data/hits.log", "a") as f:
            f.write(f"{time.time():.3f} {self.command} {self.path}\n")
        self.send_response(CODE)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"error": {"message": "upstream overloaded", "type": "server_error"}}).encode())
    do_GET = do_POST = _any
    def log_message(self, *a):
        pass
http.server.ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
PYAPP
  sed -i "s/os.environ.get(\"CODE\", \"500\")/os.environ.get(\"CODE\", \"${2:-500}\")/" "$1/app.py"
}

# flaky_upstream NAME [CODE] -> flaky_app in $KL_STATE/NAME, run as container NAME on Docker
# network kl-llm (NAME:8080)
flaky_upstream() {
  docker network create kl-llm >/dev/null 2>&1 || true
  flaky_app "$KL_STATE/$1" "${2:-500}"
  docker rm -f "$1" >/dev/null 2>&1
  docker run -d --name "$1" --network kl-llm -v "$KL_STATE/$1:/data" python:3.12-alpine python /data/app.py >/dev/null
}

# flaky_hits NAME -> how many requests the upstream in $KL_STATE/NAME has had
flaky_hits() { local n; n=$(grep -c . "$KL_STATE/$1/hits.log" 2>/dev/null); echo "${n:-0}"; }

# gw_wait [PORT] [SECONDS] -> wait until a LiteLLM gateway on 127.0.0.1:PORT (4000) is live
gw_wait() {
  local i
  for i in $(seq "${2:-180}"); do
    curl -sf -m 2 "127.0.0.1:${1:-4000}/health/liveliness" >/dev/null && return 0
    sleep 1
  done
  return 1
}

# gw_chat KEY MODEL [PORT] -> a short chat request through the gateway; prints the HTTP status,
# leaves the headers in $GW_HEADERS and the body in $GW_BODY (files)
gw_chat() {
  GW_HEADERS=${GW_HEADERS:-$(mktemp)} GW_BODY=${GW_BODY:-$(mktemp)}
  curl -s -m "${GW_TIMEOUT:-120}" -D "$GW_HEADERS" -o "$GW_BODY" -w '%{http_code}' "127.0.0.1:${3:-4000}/v1/chat/completions" \
    -H "Authorization: Bearer $1" -H 'Content-Type: application/json' \
    -d "{\"model\": \"$2\", \"messages\": [{\"role\": \"user\", \"content\": \"Reply with the word ok.\"}], \"max_tokens\": 8, \"temperature\": 0}"
}

# env_get FILE NAME -> the value of NAME in a .env file (quotes stripped)
env_get() { sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*//p" "$1" 2>/dev/null | tail -1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"; }

# ---------- Retrieval helpers (AI engineering: runbook search with pgvector, BM25 and a re-ranker) ----------
RAG_IMAGE=kl-rag:1
RERANK_IMAGE=kl-rerank:1
PGV_IMAGE=pgvector/pgvector:0.8.7-pg16-bookworm
LLM_RERANK=/models/bge-reranker-v2-m3-q4_k_m.gguf
RAG_KIT=/opt/kubelab/rag
RAG_FACTS=$KL_STATE/rag.json

# rag_start [nokit] -> `ragpy` for the lab user: python in kl-rag:1 (psycopg, pgvector, numpy,
# openai) as the caller, with /lab mounted and the VM's network, from the current folder under
# /lab; RAG_* variables pass through. Also copies ragkit.py to /lab (not with nokit).
rag_start() {
  cat >/usr/local/bin/ragpy <<'WRAP'
#!/bin/bash
# Lab Python for the Retrieval labs: kl-rag:1 (python 3.12, psycopg, pgvector, numpy, openai).
wd=$PWD
case "$wd/" in /lab/*) ;; *) wd=/lab ;; esac
envs=()
while IFS= read -r v; do envs+=(-e "$v"); done < <(compgen -e | grep -E '^RAG_')
tty=()
[ -t 0 ] && [ -t 1 ] && tty=(-t)
exec docker run --rm -i "${tty[@]}" --network host -u "$(id -u):$(id -g)" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
  "${envs[@]}" -v /lab:/lab -w "$wd" kl-rag:1 python "$@"
WRAP
  chmod 755 /usr/local/bin/ragpy
  on_reset 'rm -f /usr/local/bin/ragpy'
  mkdir -p /lab
  [ "${1:-}" = nokit ] || install -o "$(lab_user)" -m 644 "$RAG_KIT/ragkit.py" /lab/ragkit.py
}

# rag_corpus [--long] [--stale] [--dups] [--acl] -> this run's runbooks in /lab/runbooks
# (corpus.py), their facts in $RAG_FACTS
rag_corpus() {
  python3 "$RAG_KIT/corpus.py" write /lab/runbooks "$RAG_FACTS" "$@"
  chown -R "$(lab_user)": /lab/runbooks
}

# rag_give FILE... -> copy the team's scripts from the kit to /lab (owned by the lab user):
# index.py (one chunk per ## section, table chunks), bm25.py (keyword search), search.py (hybrid)
rag_give() {
  local f
  for f in "$@"; do install -o "$(lab_user)" -m 644 "$RAG_KIT/lab/$f" "/lab/$f"; done
}

# rag_fact NAME -> one of this run's facts (standby, vaultpath, ...); rag_code ID -> a page's error code
rag_fact() { jq -r --arg k "$1" '.[$k] // empty' "$RAG_FACTS"; }
rag_code() { jq -r --arg k "$1" '.codes[$k] // empty' "$RAG_FACTS"; }

# rag_emb -> container emb: bge-small embeddings on 127.0.0.1:8081, /metrics on
rag_emb() { llm_serve emb 8081 "$LLM_EMBED" --embeddings --metrics && llm_wait 8081 60; }

# rag_pg -> container pg: PostgreSQL 16 with pgvector on 127.0.0.1:5432, database rag, password lab
rag_pg() {
  docker rm -f pg >/dev/null 2>&1
  docker run -d --name pg -p 127.0.0.1:5432:5432 -e POSTGRES_PASSWORD=lab -e POSTGRES_DB=rag "$PGV_IMAGE" >/dev/null &&
    rag_pg_wait
}
# rag_pg_wait [SECONDS] -> wait until container pg accepts TCP connections (not just the init server)
rag_pg_wait() {
  local i
  for i in $(seq "${1:-60}"); do
    docker exec pg pg_isready -h 127.0.0.1 -U postgres -q 2>/dev/null && return 0
    sleep 1
  done
  return 1
}

# rag_sql 'SQL' -> run SQL in database rag of container pg (tab-separated, no headers)
rag_sql() { docker exec -i pg psql -U postgres -d rag -tAX -F $'\t' -c "$1" 2>/dev/null; }

# rag_teams [ROWS] [TEAMS] -> table docs (id, team, emb vector(64)) in container pg: ROWS (100000)
# random unit-ish vectors spread over TEAMS (50) teams, with an HNSW cosine index; for the
# filtered-search labs (the vectors stand in for embeddings, so no model is needed)
rag_teams() {
  local rows=${1:-100000} teams=${2:-50}
  rag_sql "CREATE EXTENSION IF NOT EXISTS vector" >/dev/null
  docker exec -i pg psql -U postgres -d rag -qtAX -v ON_ERROR_STOP=1 >/dev/null <<SQL
DROP TABLE IF EXISTS docs;
CREATE TABLE docs (id bigint PRIMARY KEY, team int NOT NULL, emb vector(64) NOT NULL);
INSERT INTO docs SELECT g, (random() * ($teams - 1))::int + 1,
  (SELECT array_agg(random() - 0.5)::vector(64) FROM generate_series(1, 64) WHERE g > 0)
  FROM generate_series(1, $rows) g;
SET maintenance_work_mem = '256MB';
SET max_parallel_maintenance_workers = 0;
CREATE INDEX docs_emb_hnsw ON docs USING hnsw (emb vector_cosine_ops);
ANALYZE docs;
SQL
}
# rag_exact TEAM DOC -> the exact 10 nearest docs of TEAM to DOC's vector (a sequential scan), one id per line
rag_exact() { rag_sql "SELECT id FROM docs WHERE team = $1 ORDER BY (emb <=> (SELECT emb FROM docs WHERE id = $2)) + 0 LIMIT 10"; }
# rag_hnsw_scans -> index scans so far on the HNSW indexes of table docs
rag_hnsw_scans() {
  rag_sql "SELECT pg_stat_clear_snapshot(); SELECT coalesce(sum(s.idx_scan), 0) FROM pg_stat_user_indexes s
    JOIN pg_class c ON c.oid = s.indexrelid JOIN pg_am a ON a.oid = c.relam WHERE s.relname = 'docs' AND a.amname = 'hnsw'" | tail -1
}
QDRANT_IMAGE=qdrant/qdrant:v1.20.0
# rag_qdrant -> container qdrant (REST on 127.0.0.1:6333), empty
rag_qdrant() {
  docker rm -f qdrant >/dev/null 2>&1
  docker run -d --name qdrant -p 127.0.0.1:6333:6333 "$QDRANT_IMAGE" >/dev/null &&
    eventually 60 'curl -sf -m 2 127.0.0.1:6333/readyz' >/dev/null
}

# rag_rerank -> container rerank: bge-reranker-v2-m3 (kl-rerank:1) on 127.0.0.1:8082, /metrics on
rag_rerank() {
  docker network create kl-llm >/dev/null 2>&1 || true
  docker rm -f rerank >/dev/null 2>&1
  docker run -d --name rerank --network kl-llm -p 127.0.0.1:8082:8080 "$RERANK_IMAGE" \
    -m "$LLM_RERANK" --reranking --metrics --host 0.0.0.0 --port 8080 >/dev/null && llm_wait 8082 90
}

# rag_chat -> container chat: Qwen2.5 0.5B on 127.0.0.1:8080 (4096-token context, one slot, /metrics on)
rag_chat() { llm_serve chat 8080 "$LLM_SMALL" -c 4096 -np 1 --metrics && llm_wait 8080 90; }

# rag_tokens PORT -> prompt tokens the llama.cpp server on PORT has processed so far (/metrics)
rag_tokens() { curl -s -m 5 "127.0.0.1:$1/metrics" | awk '$1 == "llamacpp:prompt_tokens_total" {printf "%d\n", $2}'; }

# rag_as_user CMD... -> run CMD in /lab as the lab user (with ragpy on the PATH)
rag_as_user() { as_user "cd /lab && $*"; }

# rag_eval KINDS|FILE [CMD...] -> run CMD (default: python search.py) in /lab, in kl-rag:1 as the
# lab user, once per hidden question of KINDS (corpus.py questions, comma-separated) or of the
# JSON-lines FILE (an absolute path); a question's "args" go before it.
# Scores in $RAG_OUT (eval.py's JSON): results[].{q,kind,want,got,rank,rc,raw}.
rag_eval() {
  local kinds=$1 d u
  shift
  [ $# -gt 0 ] || set -- python search.py
  d=$(mktemp -d)
  chmod 777 "$d"
  u=$(lab_user)
  case "$kinds" in
    /*) cp "$kinds" "$d/q.jsonl" ;; # a questions file of its own (JSON lines: q, want)
    *) python3 "$RAG_KIT/corpus.py" questions "$RAG_FACTS" "$kinds" >"$d/q.jsonl" ;;
  esac
  RAG_OUT=$KL_STATE/rag-eval.json
  docker run --rm --network host -u "$(id -u "$u"):$(id -g "$u")" -e HOME=/tmp -e PYTHONDONTWRITEBYTECODE=1 \
    -v /lab:/lab -v "$d:/kl" -v "$RAG_KIT/eval.py:/kl-eval.py:ro" -w /lab "$RAG_IMAGE" \
    python /kl-eval.py /kl/q.jsonl /kl/out.json -- "$@" >/dev/null 2>&1
  cp "$d/out.json" "$RAG_OUT" 2>/dev/null || echo '{"results": []}' >"$RAG_OUT"
  rm -rf "$d"
}

# rag_rate KIND hit1|hit3 -> the percentage (integer) of KIND's questions in $RAG_OUT whose
# wanted runbook came first (hit1) or in the top 3 (hit3); KIND "all" = every scored question
rag_rate() {
  jq -r --arg k "$1" --arg m "$2" '
    [.results[] | select(($k == "all" or .kind == $k) and (.want | length) > 0)] as $r
    | if ($r | length) == 0 then 0
      else ([$r[] | select(if $m == "hit1" then .rank == 1 else (.rank >= 1 and .rank <= 3) end)] | length) * 100 / ($r | length) | floor
      end' "$RAG_OUT" 2>/dev/null || echo 0
}

# rj 'JQ' -> true when the jq expression holds for $RAG_OUT
rj() { jq -e "$1" "$RAG_OUT" >/dev/null 2>&1; }

# rag_ran_ok -> every question in $RAG_OUT ran, exited 0 and printed a JSON list
rag_ran_ok() { rj '(.results | length) > 0 and all(.results[]; .rc == 0 and .got != null)'; }

# rag_misses [KIND] -> one info line per question (of KIND) whose wanted runbook missed the top 3
rag_misses() {
  jq -r --arg k "${1:-all}" '.results[] | select(($k == "all" or .kind == $k) and (.want | length) > 0 and (.rank < 1 or .rank > 3))
    | "missed: \(.q[0:70]) -> wanted \(.want[0]), got \(.got // ["(error)"] | join(", "))"' "$RAG_OUT" 2>/dev/null |
    head -"${RAG_MISSES:-6}" | while IFS= read -r l; do info "$l"; done
}

# ---------- MCP helpers (programming: MCP tool servers; image kl-mcp:1 = python:3.12-slim + mcp 2.3.0) ----------
MCP_IMAGE=kl-mcp:1

# mcp_start -> `mcpy` (python in kl-mcp:1, the mcp SDK installed) and `mcp-call` (a small client:
# list / call TOOL JSON / resources / read URI) for the lab user; both run as the caller with
# /lab mounted and the host's network, from the current folder
mcp_start() {
  cat >/usr/local/bin/mcpy <<'WRAP'
#!/bin/bash
# Lab Python with the MCP SDK (mcp 2.3.0): runs in kl-mcp:1, sees /lab and the VM's network.
wd=$PWD
case "$wd/" in /lab/*) ;; *) wd=/lab ;; esac
envs=()
while IFS= read -r v; do envs+=(-e "$v"); done < <(compgen -e | grep -E '^MCP_')
tty=()
[ -t 0 ] && [ -t 1 ] && tty=(-t)
exec docker run --rm -i "${tty[@]}" --network host -u "$(id -u):$(id -g)" -e HOME=/tmp "${envs[@]}" \
  -v /lab:/lab -w "$wd" kl-mcp:1 python "$@"
WRAP
  chmod 755 /usr/local/bin/mcpy
  on_reset 'rm -f /usr/local/bin/mcpy'
  mkdir -p /usr/local/share/kl-mcp
  cat >/usr/local/share/kl-mcp/mcp_call.py <<'PYCALL'
"""mcp-call: a small MCP client for trying a server by hand.

  mcp-call list                     tools, with their input schemas
  mcp-call call TOOL '{"a": 1}'     call a tool with JSON arguments
  mcp-call resources                resources and resource templates
  mcp-call read URI                 read a resource
Server: stdio, started with $MCP_CMD (default "python server.py" in the current folder);
or HTTP with --url URL [--token TOKEN].
"""
import anyio, argparse, json, os, shlex, sys
from mcp.client.session import ClientSession
from mcp.client.stdio import StdioServerParameters, stdio_client
from mcp.client.streamable_http import create_mcp_http_client, streamable_http_client

ap = argparse.ArgumentParser(prog="mcp-call", description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
ap.add_argument("--url")
ap.add_argument("--token", default=os.environ.get("MCP_TOKEN"))
ap.add_argument("what", choices=["list", "call", "resources", "read"])
ap.add_argument("rest", nargs="*")
a = ap.parse_args()

async def run(s):
    init = await s.initialize()
    if a.what == "list":
        print(f"server: {init.server_info.name}")
        for t in (await s.list_tools()).tools:
            print(f"\n{t.name}: {t.description or ''}\n  input: {json.dumps(t.input_schema)}")
    elif a.what == "call":
        res = await s.call_tool(a.rest[0], json.loads(a.rest[1]) if len(a.rest) > 1 else {})
        print("ERROR" if res.is_error else "OK")
        for c in res.content:
            print(getattr(c, "text", c))
    elif a.what == "resources":
        for r in (await s.list_resources()).resources:
            print("resource", r.uri, "-", r.description or r.name)
        for t in (await s.list_resource_templates()).resource_templates:
            print("template", t.uri_template, "-", t.description or t.name)
    else:
        for c in (await s.read_resource(a.rest[0])).contents:
            print(getattr(c, "text", c))

async def main():
    if a.url:
        headers = {"Authorization": f"Bearer {a.token}"} if a.token else {}
        async with create_mcp_http_client(headers=headers) as http:
            async with streamable_http_client(a.url, http_client=http) as st:
                async with ClientSession(st[0], st[1]) as s:
                    await run(s)
    else:
        cmd = shlex.split(os.environ.get("MCP_CMD") or "python server.py")
        async with stdio_client(StdioServerParameters(command=cmd[0], args=cmd[1:], env=dict(os.environ))) as (r, w):
            async with ClientSession(r, w) as s:
                await run(s)

try:
    anyio.run(main)
except Exception as e:
    print(f"mcp-call: {type(e).__name__}: {e}", file=sys.stderr)
    sys.exit(1)
PYCALL
  cat >/usr/local/bin/mcp-call <<'WRAP'
#!/bin/bash
# mcp-call: try an MCP server by hand (see mcp-call -h); runs in kl-mcp:1 like mcpy
wd=$PWD
case "$wd/" in /lab/*) ;; *) wd=/lab ;; esac
envs=()
while IFS= read -r v; do envs+=(-e "$v"); done < <(compgen -e | grep -E '^MCP_')
exec docker run --rm -i --network host -u "$(id -u):$(id -g)" -e HOME=/tmp "${envs[@]}" \
  -v /lab:/lab -v /usr/local/share/kl-mcp:/kl-mcp:ro -w "$wd" kl-mcp:1 python /kl-mcp/mcp_call.py "$@"
WRAP
  chmod 755 /usr/local/bin/mcp-call
  on_reset 'rm -rf /usr/local/bin/mcp-call /usr/local/share/kl-mcp'
}

# mcp_test <<'PY' ... PY -> run hidden client code against the learner's MCP server and print
# the JSON it returns (also left in $MCP_OUT, a file). The code defines `async def test(s)`,
# s being an initialised ClientSession, and returns something JSON-serialisable. The server
# is started over stdio with MCP_CMD (default "python /lab/server.py", run in kl-mcp:1 with
# /lab mounted, as the lab user, from /lab); with MCP_URL set, the client connects there over
# streamable HTTP instead, sending MCP_TOKEN as a bearer token when set. In the code:
#   await call(s, tool, args) -> {"error": bool, "text": str, "structured": ..., "seconds": float}
#   tools(listing) -> {name: {"description": ..., "schema": ...}}
#   INIT -> the initialize result (INIT.server_info.name)
# gomcp_start [DIR] -> a `go` command for the lab user from kl-mcp-go:1 (Go 1.25, the Go MCP SDK
# v1.8.0 in a read-only module cache, offline, CGO off so binaries are static and run in the
# Python test client's container too); DIR (default /lab/gomcp) gets go.mod and go.sum for it
gomcp_start() {
  local dir=${1:-/lab/gomcp}
  docker volume create kl-gocache-mcp >/dev/null
  docker run --rm -v kl-gocache-mcp:/c alpine:3.22 chmod 1777 /c
  cat >/usr/local/bin/go <<'WRAP'
#!/bin/bash
# Lab Go for the MCP labs: kl-mcp-go:1 (go 1.25, go-sdk v1.8.0 offline) as you, seeing /lab.
wd=$PWD
case "$wd/" in /lab/*) ;; *) wd=/lab ;; esac
tty=()
[ -t 0 ] && [ -t 1 ] && tty=(-t)
exec docker run --rm -i "${tty[@]}" --network none -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -e GOCACHE=/gocache/build -e GOPATH=/gocache/u$(id -u) -v kl-gocache-mcp:/gocache -v /lab:/lab -w "$wd" kl-mcp-go:1 go "$@"
WRAP
  chmod 755 /usr/local/bin/go
  on_reset 'rm -f /usr/local/bin/go'
  mkdir -p "$dir"
  docker run --rm kl-mcp-go:1 cat /opt/mcp-template/go.mod >"$dir/go.mod"
  docker run --rm kl-mcp-go:1 cat /opt/mcp-template/go.sum >"$dir/go.sum"
  chown -R "$(lab_user)": "$dir"
}
# gomcp_build [DIR] -> build DIR (default /lab/gomcp) as the lab user into DIR/server; prints errors
gomcp_build() {
  local dir=${1:-/lab/gomcp}
  rm -f "$dir/server"
  as_user "cd '$dir' && go build -o server . 2>&1 | tail -15" && [ -x "$dir/server" ]
}
mcp_test() {
  local d rc
  d=$(mktemp -d)
  chmod 755 "$d"
  cat >"$d/test.py"
  cat >"$d/run.py" <<'PYRUN'
import anyio, json, os, shlex, sys, time, traceback
from mcp.client.session import ClientSession
from mcp.client.stdio import StdioServerParameters, stdio_client
from mcp.client.streamable_http import create_mcp_http_client, streamable_http_client

INIT = None

def text_of(res):
    return "\n".join(getattr(c, "text", "") or "" for c in (getattr(res, "content", None) or []))

async def call(s, tool, args=None, timeout=60):
    t0 = time.monotonic()
    try:
        with anyio.fail_after(timeout):
            res = await s.call_tool(tool, args or {})
        return {"error": bool(getattr(res, "is_error", False)), "text": text_of(res),
                "structured": getattr(res, "structured_content", None), "seconds": round(time.monotonic() - t0, 2)}
    except TimeoutError:
        return {"error": True, "text": "CLIENT TIMEOUT", "structured": None, "seconds": round(time.monotonic() - t0, 2)}
    except Exception as e:
        return {"error": True, "text": f"EXCEPTION {type(e).__name__}: {e}", "structured": None, "seconds": round(time.monotonic() - t0, 2)}

def tools(listing):
    return {t.name: {"description": t.description or "", "schema": t.input_schema} for t in listing.tools}

exec(open(sys.argv[1]).read())

async def session(run):
    global INIT
    url = os.environ.get("MCP_URL")
    if url:
        headers = {"Authorization": f"Bearer {os.environ['MCP_TOKEN']}"} if os.environ.get("MCP_TOKEN") else {}
        async with create_mcp_http_client(headers=headers) as http:
            async with streamable_http_client(url, http_client=http) as streams:
                async with ClientSession(streams[0], streams[1]) as s:
                    INIT = await s.initialize()
                    return await run(s)
    cmd = shlex.split(os.environ.get("MCP_CMD") or "python /lab/server.py")
    params = StdioServerParameters(command=cmd[0], args=cmd[1:], cwd="/lab", env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"})
    async with stdio_client(params, errlog=open("/tmp/server-stderr.log", "w")) as (r, w):
        async with ClientSession(r, w) as s:
            INIT = await s.initialize()
            return await run(s)

async def main():
    with anyio.fail_after(float(os.environ.get("MCP_TEST_TIMEOUT", "150"))):
        return await session(test)

try:
    out = anyio.run(main)
except BaseException:
    traceback.print_exc()
    try:
        print(open("/tmp/server-stderr.log").read()[-1500:], file=sys.stderr)
    except OSError:
        pass
    sys.exit(3)
print("MCP-RESULT " + json.dumps(out))
PYRUN
  local uid
  uid=$(id -u "$(lab_user)")
  # shellcheck disable=SC2086
  timeout 200 docker run --rm -i --network host -u "$uid:$uid" -e HOME=/tmp \
    -e MCP_CMD="${MCP_CMD:-}" -e MCP_URL="${MCP_URL:-}" -e MCP_TOKEN="${MCP_TOKEN:-}" ${MCP_DOCKER_OPTS:-} \
    -v /lab:/lab -v "$d:/kltest:ro" -w /lab "$MCP_IMAGE" python /kltest/run.py /kltest/test.py >"$d/out" 2>&1
  rc=$?
  MCP_OUT=${MCP_OUT:-$(mktemp)}
  sed -n 's/^MCP-RESULT //p' "$d/out" | tail -1 >"$MCP_OUT"
  if [ "$rc" -ne 0 ] || [ ! -s "$MCP_OUT" ]; then
    grep -v '^MCP-RESULT ' "$d/out" | tail -15
    rc=1
  fi
  rm -rf "$d"
  return "$rc"
}

# mj 'JQ' -> run a jq filter over the last mcp_test result ($MCP_OUT); true when it's truthy
mj() { jq -e "$1" "$MCP_OUT" >/dev/null 2>&1; }

# ---------- algorithms helper ----------
# algo_check <<'EOF' ... EOF -> stdin holds hidden Python tests, a line "---GO---", then
# hidden Go tests. They run against /lab/solution.py and /lab/solution.go; the check
# passes when either language's tests pass, so learners pick the language they like.
algo_check() {
  local all py gosrc d prc=9 grc=9 pout="" gout=""
  all=$(cat)
  py=${all%%---GO---*}
  gosrc=${all#*---GO---}
  if [ -f /lab/solution.py ]; then
    d=$(mktemp -d)
    printf '%s\n' "$py" >"$d/t.py"
    pout=$(cd /lab && PYTHONPATH=/lab timeout 120 python3 -B "$d/t.py" 2>&1); prc=$?
    rm -rf "$d"
  fi
  if [ -f /lab/solution.go ]; then
    gout=$(printf '%s\n' "$gosrc" | go_test); grc=$?
  fi
  if [ "$prc" = 0 ]; then info "Python (/lab/solution.py): hidden tests pass"; else info "Python (/lab/solution.py): not passing yet"; fi
  if [ "$grc" = 0 ]; then info "Go (/lab/solution.go): hidden tests pass"; else info "Go (/lab/solution.go): not passing yet"; fi
  if [ "$prc" != 0 ] && [ "$grc" != 0 ]; then
    [ -n "$pout" ] && { echo "  --- Python test output (last lines) ---"; tail -12 <<<"$pout" | sed 's/^/  /'; }
    [ -n "$gout" ] && { echo "  --- Go test output (last lines) ---"; tail -12 <<<"$gout" | sed 's/^/  /'; }
  fi
  check "hidden tests pass in Python or Go" '[ "$prc" = 0 ] || [ "$grc" = 0 ]'
}

# ---------- PostgreSQL replication and PgBouncer helpers ----------
PGB_IMAGE=edoburu/pgbouncer:v1.24.1-p1
# pgb_image -> make sure the PgBouncer image exists and survives resets, also on VMs built
# before the image joined images.txt
pgb_image() {
  docker image inspect "$PGB_IMAGE" >/dev/null 2>&1 || docker pull -q "$PGB_IMAGE" >/dev/null || return 1
  local p=$KL_STATE/pristine
  grep -qxF "$PGB_IMAGE" "$p/image-refs.txt" && return 0
  docker image inspect -f '{{.Id}}' "$PGB_IMAGE" >>"$p/images.txt"
  echo "$PGB_IMAGE" >>"$p/image-refs.txt"
  LC_ALL=C sort -u -o "$p/images.txt" "$p/images.txt"
  LC_ALL=C sort -u -o "$p/image-refs.txt" "$p/image-refs.txt"
}
# pg_x NAME 'SQL' -> run SQL in the PostgreSQL container NAME and print bare rows
pg_x() { docker exec -i "$1" psql -h 127.0.0.1 -U lab -d lab -v ON_ERROR_STOP=1 -qAt -c "$2"; }
# pg_primary NAME NETWORK [postgres flags...] -> a primary on NETWORK that allows replication,
# with its data in the volume NAME-data
pg_primary() {
  local n=$1 net=$2; shift 2
  docker network create "$net" >/dev/null 2>&1 || true
  docker run -d --name "$n" --network "$net" -e POSTGRES_USER=lab -e POSTGRES_PASSWORD=lab -e POSTGRES_DB=lab \
    -v "$n-data:/var/lib/postgresql/data" postgres:16-alpine -c wal_level=replica "$@" >/dev/null
  eventually 60 "pg_x '$n' 'select 1'" || return 1
  docker exec "$n" sh -c "echo 'host replication lab all scram-sha-256' >> /var/lib/postgresql/data/pg_hba.conf"
  pg_x "$n" 'SELECT pg_reload_conf()' >/dev/null
}
# pg_standby NAME NETWORK PRIMARY [APP_NAME] [SLOT] -> a streaming standby of PRIMARY
pg_standby() {
  local n=$1 net=$2 pri=$3 app=${4:-} slot=${5:-} d=/var/lib/postgresql/data
  docker run --rm --network "$net" -e PGPASSWORD=lab -v "$n-data:$d" postgres:16-alpine \
    su-exec postgres pg_basebackup -h "$pri" -U lab -D "$d" -R -X stream -c fast ${slot:+-C -S "$slot"} || return 1
  if [ -n "$app" ]; then
    docker run --rm -v "$n-data:$d" postgres:16-alpine \
      sed -i "s/^primary_conninfo = '/primary_conninfo = 'application_name=$app /" "$d/postgresql.auto.conf"
  fi
  docker run -d --name "$n" --network "$net" -v "$n-data:$d" postgres:16-alpine >/dev/null
  eventually 60 "[ \"\$(pg_x '$n' 'SELECT pg_is_in_recovery()')\" = t ]"
}
# c_veth NAME -> the host-side veth of a container's eth0, for tc netem on that link
c_veth() {
  local i; i=$(docker exec "$1" cat /sys/class/net/eth0/iflink) || return 1
  grep -lx "$i" /sys/class/net/*/ifindex | cut -d/ -f5
}

# ---------- PostgreSQL helper ----------
# pg_start -> run PostgreSQL as container kl-pg (database and user "lab")
pg_start() {
  docker rm -f kl-pg >/dev/null 2>&1 || true
  docker run -d --name kl-pg -e POSTGRES_USER=lab -e POSTGRES_PASSWORD=lab -e POSTGRES_DB=lab postgres:16-alpine >/dev/null
  # the image restarts the server after init, so require a real TCP connection
  eventually 60 "docker exec kl-pg psql -h 127.0.0.1 -U lab -d lab -c 'select 1'"
}
# pg_sql 'SQL' -> run SQL and print bare rows; pg_sql with no argument reads stdin
pg_sql() {
  if [ $# -gt 0 ]; then
    docker exec -i kl-pg psql -h 127.0.0.1 -U lab -d lab -v ON_ERROR_STOP=1 -qAt -c "$1"
  else
    docker exec -i kl-pg psql -h 127.0.0.1 -U lab -d lab -v ON_ERROR_STOP=1 -qAt
  fi
}

# ---------- docker helpers ----------
# ---------- TLS & PKI helpers ----------
# Keys are EC P-256, or RSA 2048 with TLS_KEY=rsa. An existing PREFIX.key is reused, so
# several certificates can share a key. Certificates are signed with `openssl ca`, so
# TLS_START/TLS_END (YYYYMMDDHHMMSSZ, e.g. from `date -u -d '-1 year' +%Y%m%d%H%M%SZ`) can
# make expired or not-yet-valid ones; otherwise TLS_DAYS (default 365) from now.
tls_key() {
  [ -f "$1" ] && return 0
  if [ "${TLS_KEY:-ec}" = rsa ]; then
    openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$1" 2>/dev/null
  else
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$1" 2>/dev/null
  fi
}

# tls_sign CA_PREFIX CSR OUT 'EXT' — sign CSR with CA_PREFIX.pem/.key; EXT is extension
# lines joined by \n (printf %b). The CSR's subject is kept as it is.
tls_sign() {
  local ca=$1 csr=$2 out=$3 ext=$4 t
  t=$(mktemp -d)
  : >"$t/index.txt"
  openssl rand -hex 16 >"$t/serial"
  printf '[ca]\ndefault_ca=d\n[d]\ndatabase=%s/index.txt\nnew_certs_dir=%s\nserial=%s/serial\ndefault_md=sha256\npolicy=p\nunique_subject=no\nemail_in_dn=no\n[p]\ncommonName=supplied\n[x]\n%b\n' \
    "$t" "$t" "$t" "$ext" >"$t/ca.cnf"
  local dates=(-days "${TLS_DAYS:-365}")
  [ -n "${TLS_START:-}" ] && dates=(-startdate "$TLS_START" -enddate "$TLS_END")
  if ! openssl ca -batch -notext -preserveDN -config "$t/ca.cnf" -cert "$ca.pem" -keyfile "$ca.key" \
    -in "$csr" -out "$out" -extensions x "${dates[@]}" >"$t/log" 2>&1; then
    cat "$t/log" >&2
    rm -rf "$t"
    return 1
  fi
  rm -rf "$t"
}

# tls_ca PREFIX "SUBJECT" [DAYS] — a self-signed root CA (PREFIX.pem, PREFIX.key). A
# SUBJECT without a slash is a common name.
tls_ca() {
  local subj=$2
  [[ $subj == /* ]] || subj="/CN=$subj"
  tls_key "$1.key"
  openssl req -x509 -new -key "$1.key" -out "$1.pem" -days "${3:-3650}" -subj "$subj" \
    -addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign \
    -addext subjectKeyIdentifier=hash 2>/dev/null
}

# tls_int PREFIX "SUBJECT" CA_PREFIX ['EXTRA EXT'] — an intermediate CA (pathlen 0) signed
# by CA_PREFIX, valid TLS_DAYS (default 1825).
tls_int() {
  local subj=$2
  [[ $subj == /* ]] || subj="/CN=$subj"
  tls_key "$1.key"
  openssl req -new -key "$1.key" -subj "$subj" -out "$1.csr" 2>/dev/null
  TLS_DAYS=${TLS_DAYS:-1825} tls_sign "$3" "$1.csr" "$1.pem" \
    "basicConstraints=critical,CA:TRUE,pathlen:0\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid:always${4:+\n$4}"
  local rc=$?
  rm -f "$1.csr"
  return $rc
}

# tls_leaf PREFIX "SUBJECT" CA_PREFIX "SAN" ['EXTRA EXT'] — a server certificate signed by
# CA_PREFIX. SAN is like "DNS:a.lab.test,IP:127.0.0.1"; "" leaves the extension out.
tls_leaf() {
  local subj=$2 ext ku=digitalSignature
  [[ $subj == /* ]] || subj="/CN=$subj"
  tls_key "$1.key"
  openssl pkey -in "$1.key" -noout -text 2>/dev/null | grep -q '^Private-Key.*primes' && ku="$ku,keyEncipherment"
  openssl req -new -key "$1.key" -subj "$subj" -out "$1.csr" 2>/dev/null
  ext="basicConstraints=CA:FALSE\nkeyUsage=critical,$ku\nextendedKeyUsage=${TLS_EKU:-serverAuth}\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid"
  [ -n "$4" ] && ext="$ext\nsubjectAltName=$4"
  tls_sign "$3" "$1.csr" "$1.pem" "$ext${5:+\n$5}"
  local rc=$?
  rm -f "$1.csr"
  return $rc
}

# tls_pin FILE — the base64 SHA-256 of a certificate's or key's public key (SPKI pin)
tls_pin() {
  local pub
  if grep -q 'BEGIN CERTIFICATE' "$1" 2>/dev/null; then
    pub=$(openssl x509 -in "$1" -noout -pubkey 2>/dev/null)
  else
    pub=$(openssl pkey -in "$1" -pubout -passin pass: 2>/dev/null)
  fi
  [ -n "$pub" ] || return 1
  printf '%s\n' "$pub" | openssl pkey -pubin -outform DER 2>/dev/null | openssl dgst -sha256 -binary | base64
}

# tls_ok PORT NAME CAFILE [s_client options...] — true when a client that trusts only
# CAFILE completes a handshake with 127.0.0.1:PORT and verifies it as NAME. (s_client says
# "Verify return code: 0" after a failed handshake too, so the cipher and certificate count.)
tls_ok() {
  local p=$1 n=$2 ca=$3 out
  shift 3
  out=$(echo | timeout 10 openssl s_client -connect "127.0.0.1:$p" -servername "$n" -verify_hostname "$n" \
    -CAfile "$ca" -verify_return_error "$@" 2>&1)
  grep -q 'Verify return code: 0 (ok)' <<<"$out" && grep -q 'BEGIN CERTIFICATE' <<<"$out" &&
    ! grep -q 'Cipher is (NONE)' <<<"$out"
}

# tls_peer PORT [NAME] [s_client options...] — the certificate the server on 127.0.0.1:PORT
# sends, as PEM; with no NAME (or ""), the client sends no SNI
tls_peer() {
  local p=$1 n=${2:-}
  shift 2 2>/dev/null || shift $#
  if [ -n "$n" ]; then set -- -servername "$n" "$@"; else set -- -noservername "$@"; fi
  echo | timeout 10 openssl s_client -connect "127.0.0.1:$p" "$@" 2>/dev/null | openssl x509 2>/dev/null
}

# tls_serve PORT CHAIN KEY [CLIENT_CA] — an HTTPS server answering "ok" on 127.0.0.1:PORT,
# in the background for up to 60s (pid in TLS_PID); fails when it can't load the files.
# Stop it with tls_stop.
tls_serve() {
  python3 - "$@" >/dev/null 2>&1 <<'PY' &
import http.server, ssl, sys, threading
port, chain, key = int(sys.argv[1]), sys.argv[2], sys.argv[3]
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(chain, key)
if len(sys.argv) > 4:
    ctx.verify_mode = ssl.CERT_REQUIRED
    ctx.load_verify_locations(sys.argv[4])
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"ok\n")
    def log_message(self, *a):
        pass
s = http.server.ThreadingHTTPServer(("127.0.0.1", port), H)
s.socket = ctx.wrap_socket(s.socket, server_side=True, do_handshake_on_connect=False)
threading.Timer(60, s.shutdown).start()
s.serve_forever()
PY
  TLS_PID=$!
  local i
  for i in $(seq 50); do
    kill -0 "$TLS_PID" 2>/dev/null || return 1
    ss -ltnH "sport = :$1" 2>/dev/null | grep -q . && return 0
    sleep 0.1
  done
  return 1
}
tls_stop() {
  [ -n "${TLS_PID:-}" ] || return 0
  kill "$TLS_PID" 2>/dev/null
  wait "$TLS_PID" 2>/dev/null
  TLS_PID=
}

# tls_nginx NAME PORT DIR — nginx in container kl-NAME on 127.0.0.1:PORT, with DIR (its
# *.conf files and certificates) mounted at /etc/nginx/conf.d. Removed on reset.
tls_nginx() {
  docker rm -f "kl-$1" >/dev/null 2>&1
  docker run -d --name "kl-$1" -p "127.0.0.1:$2:443" -v "$3:/etc/nginx/conf.d" nginx:1.27-alpine >/dev/null
}

# tls_wait PORT [SECONDS] — wait until a TLS server on 127.0.0.1:PORT completes a handshake
# (a published Docker port accepts connections before the server in it is ready)
tls_wait() {
  local i
  for i in $(seq $((${2:-10} * 2))); do
    echo | timeout 3 openssl s_client -connect "127.0.0.1:$1" 2>/dev/null | grep -q 'BEGIN CERTIFICATE' && return 0
    sleep 0.5
  done
  return 1
}

# port_wait PORT [SECONDS] — wait until something listens on PORT, without connecting to it
port_wait() {
  local i
  for i in $(seq $((${2:-10} * 5))); do
    ss -ltnH "sport = :$1" 2>/dev/null | grep -q . && return 0
    sleep 0.2
  done
  return 1
}

c_running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = true ]; }
c_exists() { docker inspect "$1" >/dev/null 2>&1; }
c_get() { docker inspect -f "$2" "$1" 2>/dev/null; } # c_get NAME '{{go template}}'
img_exists() { docker image inspect "$1" >/dev/null 2>&1; }
http_get() { curl -fsS -m 5 "$@"; }
http_code() { curl -s -o /dev/null -m 5 -w '%{http_code}' "$1"; }

# ---------- offensive-security helpers ----------
# web_target NAME PORT   (python source on stdin)
# Run a stdlib-only Python web app (the deliberately vulnerable target) in a
# container named kl-NAME, served on 127.0.0.1:PORT. The app source is read from
# stdin; $PORT is exported into it. Files the setup put in /srv/kl/NAME/files are
# mounted read-only at /files. Registers its own teardown for the next reset
# and waits until it answers.
web_target() {
  local name=$1 port=$2 dir=/srv/kl/$1
  mkdir -p "$dir"
  cat >"$dir/app.py"
  docker rm -f "kl-$name" >/dev/null 2>&1 || true
  # PORT is set per call; FLAG/SECRET/DBUSER/DBPASS are forwarded from the
  # setup environment when present, so the app source need not embed them.
  local fwd=(-e "PORT=$port")
  local v
  for v in FLAG SECRET DBUSER DBPASS; do
    [ -n "${!v:-}" ] && fwd+=(-e "$v=${!v}")
  done
  # extra files the app serves: a setup puts them in /srv/kl/NAME/files first
  [ -d "$dir/files" ] && fwd+=(-v "$dir/files:/files:ro")
  docker run -d --name "kl-$name" --restart unless-stopped \
    -p "127.0.0.1:$port:$port" "${fwd[@]}" \
    -v "$dir/app.py:/app/app.py:ro" python:3.12-alpine \
    python /app/app.py >/dev/null
  on_reset "docker rm -f kl-$name >/dev/null 2>&1; rm -rf $dir"
  eventually 20 "curl -fsS -o /dev/null http://127.0.0.1:$port/"
}

# rand_flag — a fresh unguessable flag token, e.g. KL{deadbeef...}
rand_flag() { echo "KL{$(head -c16 /dev/urandom | od -An -tx1 | tr -d ' \n')}"; }

# root_flag — plant a fresh flag in /root/flag.txt (root-only), store it as the
# expected answer, schedule its removal on the next reset, and echo it. For
# privilege-escalation tasks: the learner must become root to read it.
root_flag() {
  local f; f=$(rand_flag)
  echo "$f" > /root/flag.txt; chmod 600 /root/flag.txt; chown root:root /root/flag.txt
  echo "$f" > "$KL_STATE/answer"
  on_reset 'rm -f /root/flag.txt'
  echo "$f"
}

# check_flag [FILE] — pass when FILE (default /lab/flag.txt) holds the stored
# answer (a KL{...} token if present, otherwise the file's trimmed contents).
check_flag() {
  local file=${1:-/lab/flag.txt} want got
  want=$(cat "$KL_STATE/answer" 2>/dev/null)
  got=$(grep -oE 'KL\{[0-9a-f]+\}' "$file" 2>/dev/null | head -1)
  [ -z "$got" ] && got=$(tr -d ' \t\r\n' < "$file" 2>/dev/null)
  check_eq "flag captured in $file" "$got" "$want"
}

# ---------- kubernetes helpers ----------
k() { kubectl "$@"; }
# kj RESOURCE... JSONPATH — e.g. kj -n web deploy api '{.spec.replicas}'
kj() {
  local jp="${*: -1}"
  kubectl get "${@:1:$#-1}" -o jsonpath="$jp" 2>/dev/null
}
# kapply — apply a manifest from stdin
kapply() { kubectl apply -f - >/dev/null; }
k_exists() { kubectl get "$@" >/dev/null 2>&1; }
# ready_pods NS SELECTOR -> number of Ready pods
ready_pods() {
  kubectl get pods -n "$1" -l "$2" -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null | grep -c True
}
# k_ns NAME — (re)create a namespace for the exercise
k_ns() { kubectl create namespace "$1" --dry-run=client -o yaml | kubectl apply -f - >/dev/null; }
# k_curl NS URL -> output of curl from a throw-away pod (retried: new
# services take a moment to be programmed into kube-proxy)
k_curl() {
  local out i
  for i in 1 2 3; do
    out=$(kubectl -n "$1" run "kl-curl-$RANDOM" --rm -i --restart=Never --quiet \
      --image=curlimages/curl:8.11.1 --command -- curl -s -m 4 "$2" 2>/dev/null)
    [ -n "$out" ] && { printf '%s\n' "$out"; return 0; }
    sleep 2
  done
  return 1
}
# svc_get NS SERVICE [PATH] [PORT] -> body of an HTTP GET to the Service's ClusterIP, from this
# node (kube-proxy routes it); retried while the Service's endpoints come up
svc_get() {
  local ip out i
  ip=$(kubectl -n "$1" get svc "$2" -o jsonpath='{.spec.clusterIP}' 2>/dev/null)
  [ -n "$ip" ] || return 1
  for i in 1 2 3 4 5; do
    out=$(curl -fsS -m 4 "http://$ip:${4:-80}${3:-/}" 2>/dev/null) && { printf '%s\n' "$out"; return 0; }
    sleep 2
  done
  return 1
}
# restore a kube-system object saved at snapshot time
kl_restore_obj() { # kl_restore_obj configmap coredns
  local f="$KL_STATE/pristine/obj/$1-$2.yaml"
  [ -f "$f" ] && kubectl -n kube-system replace --force -f "$f" >/dev/null 2>&1
}
# api_up — is the API server answering?
api_up() { kubectl get --raw=/readyz >/dev/null 2>&1; }
wait_api() { eventually "${1:-180}" api_up; }
# pod_ready NS NAME -> pod has condition Ready=True
pod_ready() { [ "$(kj -n "$1" pod "$2" '{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }
# _pods_state NS ARGS... -> "ready", "stuck" or "wait" for the selected pods
_pods_state() {
  local ns=$1 j; shift
  j=$(kubectl -n "$ns" get pods "$@" -o json 2>/dev/null) || { echo stuck; return; }
  jq -r <<<"$j" '
    (if .kind == "List" then .items else [.] end) as $p
    | if ($p | length) == 0 then "stuck"
      elif all($p[]; any(.status.conditions[]?; .type == "Ready" and .status == "True")) then "ready"
      elif any($p[]; (.status.phase == "Failed" or .status.phase == "Succeeded")
          or any(.status.conditions[]?; .type == "PodScheduled" and .status == "False")
          or any(.status.containerStatuses[]?, .status.initContainerStatuses[]?;
               (.state.waiting.reason // "") | IN("ImagePullBackOff","ErrImagePull","CrashLoopBackOff","CreateContainerConfigError","InvalidImageName","RunContainerError","CreateContainerError"))
          or any(.status.containerStatuses[]?; .ready == false and .state.running.startedAt != null
               and (now - (.state.running.startedAt | fromdateiso8601)) > 25)) then "stuck"
      else "wait" end' 2>/dev/null || echo stuck
}
# _wait_state SECONDS NS ARGS... — wait for ready; give up early once pods are clearly stuck
_wait_state() {
  local t=$1 ns=$2; shift 2
  local end=$((SECONDS + t)) grace=$((SECONDS + 8)) st
  while :; do
    st=$(_pods_state "$ns" "$@")
    [ "$st" = ready ] && return 0
    [ "$st" = stuck ] && [ $SECONDS -ge $grace ] && return 1
    [ $SECONDS -ge $end ] && return 1
    sleep 2
  done
}
# wait_pod NS NAME [SECONDS] — wait until the pod is Ready (returns early if it is stuck)
wait_pod() { k_exists -n "$1" pod "$2" && _wait_state "${3:-60}" "$1" "$2"; }
# wait_pods NS SELECTOR [SECONDS]
wait_pods() { _wait_state "${3:-60}" "$1" -l "$2"; }
# restarts NS POD -> total container restarts
restarts() { kj -n "$1" pod "$2" '{range .status.containerStatuses[*]}{.restartCount}{"\n"}{end}' | awk '{s+=$1} END {print s+0}'; }
# on_node01 'cmd' — run a command as root on node01 (from the control plane)
on_node01() { sudo -u "$(lab_user)" ssh -o BatchMode=yes node01 sudo bash -c "$(printf '%q' "$*")"; }
# deploy_ready NS NAME -> the deployment's latest spec is fully rolled out and Ready
deploy_ready() {
  local j; j=$(kubectl -n "$1" get deploy "$2" -o json 2>/dev/null) || return 1
  jq -e '(.status.observedGeneration // 0) >= .metadata.generation
    and (.spec.replicas // 1) == (.status.updatedReplicas // 0)
    and (.spec.replicas // 1) == (.status.readyReplicas // 0)
    and (.spec.replicas // 1) == (.status.replicas // 0)' <<<"$j" >/dev/null
}
# wait_deploy NS NAME [SECONDS] — wait for a complete rollout; give up early if pods are stuck
wait_deploy() {
  k_exists -n "$1" deploy "$2" || return 1
  local end=$((SECONDS + ${3:-90})) grace=$((SECONDS + 10)) sel
  sel=$(kubectl -n "$1" get deploy "$2" -o json | jq -r '.spec.selector.matchLabels // {} | to_entries | map("\(.key)=\(.value)") | join(",")')
  while :; do
    deploy_ready "$1" "$2" && return 0
    [ $SECONDS -ge $grace ] && [ "$(_pods_state "$1" -l "$sel")" = stuck ] && return 1
    [ $SECONDS -ge $end ] && return 1
    sleep 2
  done
}
# deploy_images NS NAME -> images of the pod template
deploy_images() { kj -n "$1" deploy "$2" '{.spec.template.spec.containers[*].image}'; }
# ---------- helm helpers ----------
# helm_chart DIR NAME [VERSION] [MESSAGE] -> write a small standard chart: nginx serving
# .Values.message, with a fullname/labels helper, ConfigMap, Deployment, Service and NOTES
helm_chart() {
  local d=$1 n=$2 v=${3:-0.1.0} m=${4:-Hello from Helm}
  mkdir -p "$d/templates"
  cat >"$d/Chart.yaml" <<EOF
apiVersion: v2
name: $n
description: A small web app that serves one page
type: application
version: $v
appVersion: "1.28"
EOF
  cat >"$d/values.yaml" <<EOF
# How many pods to run
replicaCount: 1

image:
  repository: nginx
  tag: 1.28-alpine

# The page the app serves
message: "$m"

service:
  type: ClusterIP
  port: 80
EOF
  cat >"$d/templates/_helpers.tpl" <<'EOF'
{{/* The name of every object: the release name, plus the chart name unless it's already in it */}}
{{- define "__N__.fullname" -}}
{{- if contains .Chart.Name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{/* Labels on every object; the Deployment's selector uses them too */}}
{{- define "__N__.labels" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}
EOF
  cat >"$d/templates/configmap.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ include "__N__.fullname" . }}
  labels:
    {{- include "__N__.labels" . | nindent 4 }}
data:
  index.html: {{ .Values.message | quote }}
EOF
  cat >"$d/templates/deployment.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ include "__N__.fullname" . }}
  labels:
    {{- include "__N__.labels" . | nindent 4 }}
spec:
  replicas: {{ .Values.replicaCount }}
  selector:
    matchLabels:
      {{- include "__N__.labels" . | nindent 6 }}
  template:
    metadata:
      labels:
        {{- include "__N__.labels" . | nindent 8 }}
      annotations:
        checksum/page: {{ .Values.message | sha256sum }}
    spec:
      containers:
      - name: web
        image: "{{ .Values.image.repository }}:{{ .Values.image.tag }}"
        ports:
        - containerPort: 80
        readinessProbe:
          httpGet:
            path: /
            port: 80
        volumeMounts:
        - name: page
          mountPath: /usr/share/nginx/html
      volumes:
      - name: page
        configMap:
          name: {{ include "__N__.fullname" . }}
EOF
  cat >"$d/templates/service.yaml" <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: {{ include "__N__.fullname" . }}
  labels:
    {{- include "__N__.labels" . | nindent 4 }}
spec:
  type: {{ .Values.service.type }}
  selector:
    {{- include "__N__.labels" . | nindent 4 }}
  ports:
  - port: {{ .Values.service.port }}
    targetPort: 80
EOF
  cat >"$d/templates/NOTES.txt" <<'EOF'
{{ .Release.Name }} is installed in namespace {{ .Release.Namespace }}.

Try it:
  kubectl -n {{ .Release.Namespace }} port-forward svc/{{ include "__N__.fullname" . }} 8080:{{ .Values.service.port }}
  curl http://localhost:8080/
EOF
  sed -i "s/__N__/$n/g" "$d"/templates/*
  case "$d" in "$LAB"/*) chown -R "$(lab_user)": "$LAB" ;; esac
}

# ---------- Gitea helpers (Git track: LFS, credentials, pull requests; k8s: GitOps) ----------
# GITEA_URL is where the lab's Gitea answers: on the Docker host it runs in a container
# (gitea_start), on the Kubernetes lab in the cluster behind NodePort 30300 (kgitea_start).
if [ -z "${GITEA_URL:-}" ]; then
  if [ -d /etc/kubernetes ]; then GITEA_URL=http://node01:30300; else GITEA_URL=http://localhost:3000; fi
fi
# gitea_start -> a Gitea server on http://localhost:3000 (also reachable from the host's
# browser through Lima's port forwarding), with LFS, no self-registration, and the admin
# account lab-admin (password in $KL_STATE/gitea-admin). Containers go with the host reset.
gitea_start() {
  local pw
  docker rm -f kl-gitea >/dev/null 2>&1 || true
  docker run -d --name kl-gitea --network host \
    -e GITEA__security__INSTALL_LOCK=true -e GITEA__database__DB_TYPE=sqlite3 \
    -e GITEA__server__HTTP_PORT=3000 -e GITEA__server__ROOT_URL=http://localhost:3000/ -e GITEA__server__DOMAIN=localhost \
    -e GITEA__server__LFS_START_SERVER=true -e GITEA__server__START_SSH_SERVER=false -e GITEA__server__DISABLE_SSH=true \
    -e GITEA__service__DISABLE_REGISTRATION=true -e GITEA__repository__DEFAULT_BRANCH=main \
    -e GITEA__log__LEVEL=Warn -e GITEA__security__PASSWORD_COMPLEXITY=off \
    gitea/gitea:28.2.0-rootless >/dev/null || return 1
  eventually 90 'curl -fsS -m 2 $GITEA_URL/api/healthz >/dev/null' || return 1
  pw="Adm-$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  docker exec kl-gitea gitea admin user create --username lab-admin --password "$pw" \
    --email admin@lab.test --admin --must-change-password=false >/dev/null || return 1
  printf '%s\n' "$pw" >"$KL_STATE/gitea-admin"; chmod 600 "$KL_STATE/gitea-admin"
}
# git_home_guard -> the next reset puts the lab user's ~/.gitconfig back as it is now and
# removes ~/.git-credentials and any credential-cache daemon (the reset doesn't restore home)
git_home_guard() {
  local h; h=$(lab_home)
  rm -f "$KL_STATE/gitconfig.orig"
  [ -f "$h/.gitconfig" ] && cp -p "$h/.gitconfig" "$KL_STATE/gitconfig.orig"
  on_reset "h=\$(lab_home); if [ -f $KL_STATE/gitconfig.orig ]; then cp -p $KL_STATE/gitconfig.orig \$h/.gitconfig; else rm -f \$h/.gitconfig; fi; rm -rf \$h/.git-credentials \$h/.cache/git/credential \$h/.config/git/credentials; pkill -u $(lab_user) -f git-credential-cache--daemon"
}
# gitea_api METHOD PATH [JSON] -> call the API as lab-admin (PATH after /api/v1), print the body
gitea_api() {
  curl -fsS -m 10 -u "lab-admin:$(cat "$KL_STATE/gitea-admin")" -X "$1" -H 'Content-Type: application/json' \
    "$GITEA_URL/api/v1$2" ${3:+-d "$3"}
}
# gitea_as USER PASS METHOD PATH [JSON] -> the same, as another user
gitea_as() {
  curl -fsS -m 10 -u "$1:$2" -X "$3" -H 'Content-Type: application/json' "$GITEA_URL/api/v1$4" ${5:+-d "$5"}
}
# gitea_user NAME PASSWORD [FULL NAME] -> a user account (email NAME@lab.test)
gitea_user() {
  gitea_api POST /admin/users "$(jq -nc --arg u "$1" --arg p "$2" --arg f "${3:-$1}" \
    '{username: $u, password: $p, email: "\($u)@lab.test", full_name: $f, must_change_password: false}')" >/dev/null
}
# gitea_repo OWNER NAME [private] -> an empty repository owned by a user or an organisation
gitea_repo() {
  local p=false; [ "${3:-}" = private ] && p=true
  gitea_api POST "/admin/users/$1/repos" "{\"name\":\"$2\",\"default_branch\":\"main\",\"private\":$p}" >/dev/null 2>&1 ||
    gitea_api POST "/orgs/$1/repos" "{\"name\":\"$2\",\"default_branch\":\"main\",\"private\":$p}" >/dev/null
}
# gitea_url OWNER/REPO [USER:PASS] -> its clone URL (with credentials only when given, for setups)
gitea_url() { if [ -n "${2:-}" ]; then echo "http://${2}@${GITEA_URL#http://}/$1.git"; else echo "$GITEA_URL/$1.git"; fi; }
# gitea_token USER PASS NAME -> create an access token (scopes: repository and issue write, user read)
gitea_token() {
  gitea_as "$1" "$2" POST "/users/$1/tokens" "{\"name\":\"$3\",\"scopes\":[\"write:repository\",\"write:issue\",\"read:user\"]}" | jq -r .sha1
}

# gitea_dev -> the learner's Gitea account "dev" (password in $KL_STATE/dev-pass), and
# /lab/.gitea-credentials, a credential-store file the lab's clones use (see gitea_clone)
gitea_dev() {
  local pw="dev-$(head -c6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  gitea_user dev "$pw" "Lab Developer" || return 1
  printf '%s\n' "$pw" >"$KL_STATE/dev-pass"
  printf 'http://dev:%s@%s\n' "$pw" "${GITEA_URL#http://}" | lab_file /lab/.gitea-credentials 0600
}
# gitea_clone OWNER/REPO DIR [git clone options] -> a clone as the lab user that authenticates
# with /lab/.gitea-credentials (repo-local credential.helper), with a lab identity
gitea_clone() {
  local r=$1 d=$2; shift 2
  sudo -u "$(lab_user)" -H git -c credential.helper="store --file=/lab/.gitea-credentials" \
    clone -q "$@" "$GITEA_URL/$r.git" "$d" || return 1
  sudo -u "$(lab_user)" -H git -C "$d" config credential.helper "store --file=/lab/.gitea-credentials"
  sudo -u "$(lab_user)" -H git -C "$d" config user.name "Lab Developer"
  sudo -u "$(lab_user)" -H git -C "$d" config user.email dev@lab.test
}
# gitea_mirror OWNER/REPO DIR -> a bare mirror of the server's repository, as lab-admin (for checks)
gitea_mirror() {
  rm -rf "$2"
  git clone -q --mirror "$(gitea_url "$1" "lab-admin:$(cat "$KL_STATE/gitea-admin")")" "$2" 2>/dev/null
}
# gitea_media OWNER/REPO PATH [REF] -> the file's real content as served by Gitea (LFS resolved)
gitea_media() {
  curl -fsS -m 20 -u "lab-admin:$(cat "$KL_STATE/gitea-admin")" "$GITEA_URL/api/v1/repos/$1/media/$2?ref=${3:-main}"
}
# is_lfs_pointer GITDIR REV:PATH -> the blob is a Git LFS pointer
is_lfs_pointer() { git --git-dir="$1" cat-file -p "$2" 2>/dev/null | head -1 | grep -qx 'version https://git-lfs.github.com/spec/v1'; }
# max_blob GITDIR -> the size in bytes of the biggest blob reachable from any ref
max_blob() {
  git --git-dir="$1" rev-list --objects --all 2>/dev/null |
    git --git-dir="$1" cat-file --batch-check='%(objecttype) %(objectsize)' 2>/dev/null |
    awk '$1 == "blob" && $2 > m {m = $2} END {print m + 0}'
}

# kgitea_start -> Gitea in the cluster (namespace gitea, NodePort 30300 on the nodes, Service
# gitea.gitea.svc:3000 for pods such as Argo CD), with the admin lab-admin like gitea_start
kgitea_start() {
  local pw
  k_ns gitea
  kapply <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata: {name: gitea, namespace: gitea}
spec:
  selector: {matchLabels: {app: gitea}}
  template:
    metadata: {labels: {app: gitea}}
    spec:
      containers:
      - name: gitea
        image: gitea/gitea:28.2.0-rootless
        env:
        - {name: GITEA__security__INSTALL_LOCK, value: "true"}
        - {name: GITEA__database__DB_TYPE, value: sqlite3}
        - {name: GITEA__server__ROOT_URL, value: "http://node01:30300/"}
        - {name: GITEA__server__HTTP_PORT, value: "3000"}
        - {name: GITEA__server__DISABLE_SSH, value: "true"}
        - {name: GITEA__server__START_SSH_SERVER, value: "false"}
        - {name: GITEA__service__DISABLE_REGISTRATION, value: "true"}
        - {name: GITEA__repository__DEFAULT_BRANCH, value: main}
        - {name: GITEA__security__PASSWORD_COMPLEXITY, value: "off"}
        - {name: GITEA__log__LEVEL, value: Warn}
        ports: [{containerPort: 3000}]
        readinessProbe: {httpGet: {path: /api/healthz, port: 3000}}
---
apiVersion: v1
kind: Service
metadata: {name: gitea, namespace: gitea}
spec:
  type: NodePort
  selector: {app: gitea}
  ports: [{port: 3000, targetPort: 3000, nodePort: 30300}]
EOF
  wait_deploy gitea gitea 300 || return 1
  eventually 60 "curl -fsS -m 2 $GITEA_URL/api/healthz >/dev/null" || return 1
  pw="Adm-$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  kubectl -n gitea exec deploy/gitea -- gitea admin user create --username lab-admin --password "$pw" \
    --email admin@lab.test --admin --must-change-password=false >/dev/null || return 1
  printf '%s\n' "$pw" >"$KL_STATE/gitea-admin"; chmod 600 "$KL_STATE/gitea-admin"
}
# kgitea_seed OWNER/REPO DIR MESSAGE -> create the repository and push DIR's files to its main
kgitea_seed() {
  local t; t=$(mktemp -d)
  gitea_repo "${1%%/*}" "${1#*/}" || return 1
  cp -r "$2"/. "$t"/ && git -C "$t" init -q -b main && git -C "$t" add -A &&
    git -C "$t" -c user.name="Lab Developer" -c user.email=dev@lab.test commit -qm "$3" &&
    git -C "$t" push -q "$(gitea_url "$1" "dev:$(cat "$KL_STATE/dev-pass")")" main 2>/dev/null
  local rc=$?; rm -rf "$t"; return $rc
}
# argo_install -> Argo CD v3.5.7 in namespace argocd (bundled manifest, without Dex and
# notifications), ready, with its default AppProject
argo_install() {
  k_ns argocd
  zcat /opt/kubelab/argocd-v3.5.7.yaml.gz | kubectl -n argocd apply --server-side --force-conflicts -f - >/dev/null || return 1
  # look at Git every 30 seconds instead of the default 3 minutes, so labs don't wait
  kubectl -n argocd patch configmap argocd-cm --type merge -p '{"data":{"timeout.reconciliation":"30s"}}' >/dev/null
  kubectl -n argocd rollout restart statefulset/argocd-application-controller deploy/argocd-repo-server >/dev/null 2>&1
  kubectl -n argocd rollout status deploy/argocd-repo-server --timeout=300s >/dev/null &&
    kubectl -n argocd rollout status statefulset/argocd-application-controller --timeout=300s >/dev/null &&
    kubectl -n argocd rollout status deploy/argocd-server --timeout=300s >/dev/null || return 1
  eventually 60 'kubectl -n argocd get appproject default'
}
# argo_status APP -> "SYNC HEALTH" of an Argo CD Application, e.g. "Synced Healthy"
argo_status() { kubectl -n argocd get application "$1" -o jsonpath='{.status.sync.status} {.status.health.status}' 2>/dev/null; }
# argo_ok APP [SECONDS] -> wait until the Application is Synced and Healthy
argo_ok() { eventually "${2:-90}" "[ \"\$(argo_status $1)\" = 'Synced Healthy' ]"; }

# ---------- Kyverno and Prometheus helpers ----------
# kyverno_install -> Kyverno v1.19.2 (bundled manifest) in namespace kyverno, webhooks answering
kyverno_install() {
  # policy exceptions are off by default, and since 1.19 they're ignored unless
  # --exceptionNamespace says where they may live: allow them in any namespace
  zcat /opt/kubelab/kyverno-v1.19.2.yaml.gz |
    sed -E 's/^( *)- --enablePolicyException=false/\1- --enablePolicyException=true\n\1- --exceptionNamespace=*/' |
    kubectl apply --server-side --force-conflicts -f - >/dev/null || return 1
  local d
  for d in kyverno-admission-controller kyverno-background-controller kyverno-cleanup-controller kyverno-reports-controller; do
    kubectl -n kyverno rollout status deploy/$d --timeout=300s >/dev/null || return 1
  done
  # the webhooks answer a little after the pods are Ready
  eventually 120 'kubectl apply --dry-run=server -f - >/dev/null 2>&1 <<EOF
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata: {name: kl-probe}
spec:
  rules:
  - name: probe
    match: {any: [{resources: {kinds: [ConfigMap], names: [kl-probe-none]}}]}
    validate: {message: probe, pattern: {metadata: {name: "?*"}}}
EOF'
}
# kreg_start -> a registry (registry:2, no auth, plain HTTP) in namespace registry behind NodePort
# 30500, so every node and the control plane reach it as localhost:30500: containerd, cosign
# and Kyverno all use plain HTTP for localhost registries. Kyverno's admission controller is
# moved onto the host network (run kyverno_install first) so that its localhost:30500 is the
# node's NodePort too. Images pushed with kreg_push are removed from the control plane's
# containerd on reset.
kreg_start() {
  k_ns registry
  kapply <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata: {name: registry, namespace: registry}
spec:
  selector: {matchLabels: {app: registry}}
  template:
    metadata: {labels: {app: registry}}
    spec:
      containers:
      - name: registry
        image: registry:2
        env: [{name: REGISTRY_STORAGE_DELETE_ENABLED, value: "true"}]
        ports: [{containerPort: 5000}]
        readinessProbe: {httpGet: {path: /v2/, port: 5000}, periodSeconds: 3}
---
apiVersion: v1
kind: Service
metadata: {name: registry, namespace: registry}
spec:
  type: NodePort
  selector: {app: registry}
  ports: [{port: 5000, targetPort: 5000, nodePort: 30500}]
EOF
  wait_deploy registry registry 120 && eventually 60 'curl -fsS -m 3 localhost:30500/v2/ >/dev/null' || return 1
  on_reset 'ctr -n k8s.io images ls -q | grep "^localhost:30500/" | xargs -r ctr -n k8s.io images rm >/dev/null 2>&1'
  if k_exists -n kyverno deploy kyverno-admission-controller; then
    kubectl -n kyverno patch deploy kyverno-admission-controller --type=strategic \
      -p '{"spec":{"strategy":{"type":"Recreate","rollingUpdate":null},"template":{"spec":{"hostNetwork":true,"dnsPolicy":"ClusterFirstWithHostNet"}}}}' >/dev/null &&
      kubectl -n kyverno rollout status deploy/kyverno-admission-controller --timeout=240s >/dev/null || return 1
    eventually 120 'kubectl apply --dry-run=server -f - >/dev/null 2>&1 <<EOF
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata: {name: kl-probe}
spec:
  rules:
  - name: probe
    match: {any: [{resources: {kinds: [ConfigMap], names: [kl-probe-none]}}]}
    validate: {message: probe, pattern: {metadata: {name: "?*"}}}
EOF'
  fi
}
# kreg_push SOURCE REPO:TAG -> copy a pre-pulled image (its linux image for this node's
# architecture only) to localhost:30500/REPO:TAG; prints the digest it got there
kreg_push() {
  local dst=localhost:30500/$2 arch
  arch=$(dpkg --print-architecture 2>/dev/null || echo arm64)
  ctr -n k8s.io images rm "$dst" >/dev/null 2>&1
  ctr -n k8s.io images convert --platform "linux/$arch" --oci "$(kreg_full "$1")" "$dst" >/dev/null &&
    ctr -n k8s.io images push --plain-http "$dst" >/dev/null || return 1
  kreg_digest "${2%:*}" "${2##*:}"
}
# kreg_full IMAGE -> the fully qualified name containerd stores (nginx:1.27 -> docker.io/library/nginx:1.27)
kreg_full() {
  local i=$1
  case $i in */*) ;; *) i=library/$i ;; esac
  case ${i%%/*} in *.*|*:*|localhost) ;; *) i=docker.io/$i ;; esac
  echo "$i"
}
# kreg_digest REPO TAG -> the digest that REPO:TAG points at in the lab registry now
kreg_digest() {
  curl -fsSI -m 5 -H 'Accept: application/vnd.oci.image.manifest.v1+json' "localhost:30500/v2/$1/manifests/$2" |
    tr -d '\r' | awk -F': ' 'tolower($1) == "docker-content-digest" {print $2}'
}
# kreg_tags REPO -> its tags, one per line (signatures show up as sha256-<hex>.sig)
kreg_tags() { curl -fsS -m 5 "localhost:30500/v2/$1/tags/list" | jq -r '.tags[]?'; }
# kreg_sign KEY localhost:30500/REPO@DIGEST [new] -> sign with a cosign key (no password, no
# transparency log), in the format Kyverno's verifyImages reads; "new" = cosign v3's default
# bundle format, which Kyverno 1.19's ClusterPolicy verifyImages does NOT find
kreg_sign() {
  local fmt=--new-bundle-format=false
  [ "${3:-}" = new ] && fmt=
  COSIGN_PASSWORD= cosign sign --key "$1" --tlog-upload=false --use-signing-config=false $fmt -y "$2" >/dev/null 2>&1
}
# kreg_keypair DIR -> a cosign key pair without a password: DIR/cosign.key, DIR/cosign.pub
kreg_keypair() { mkdir -p "$1" && (cd "$1" && COSIGN_PASSWORD= cosign generate-key-pair >/dev/null 2>&1); }
# kyv_denied POLICY NS NAME [kubectl run flags...] -> a pod like that is refused at admission,
# naming POLICY in the error (retried for a while: new policies take a few seconds to load)
kyv_denied() {
  local p=$1 ns=$2 n=$3; shift 3
  eventually "${KYV_WAIT:-60}" "kubectl -n $ns run $n --restart=Never --dry-run=server $(printf '%q ' "$@") 2>&1 >/dev/null | grep -q -- '$p'"
}
# kyv_allowed NS NAME [kubectl run flags...] -> a pod like that is admitted (server-side dry run)
kyv_allowed() { local ns=$1 n=$2; shift 2; kubectl -n "$ns" run "$n" --restart=Never --dry-run=server "$@" >/dev/null 2>&1; }
# kyv_mode POLICY -> "enforce" when every validate rule of ClusterPolicy POLICY enforces, else "audit"
kyv_mode() {
  kubectl get clusterpolicy "$1" -o json 2>/dev/null | jq -r '(.spec.validationFailureAction // "Audit") as $d |
    [.spec.rules[] | select(.validate) | (.validate.failureAction // $d) | ascii_downcase] |
    if length > 0 and all(. == "enforce") then "enforce" else "audit" end'
}
# kyv_ready POLICY -> ClusterPolicy POLICY is Ready
kyv_ready() { eventually "${2:-60}" "[ \"\$(kubectl get clusterpolicy $1 -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' 2>/dev/null)\" = True ]"; }
# gk_install -> OPA Gatekeeper v3.23.1 (bundled manifest) in namespace gatekeeper-system: one
# webhook replica instead of three, smaller memory requests, the pre-pulled image, audit every
# 20 seconds; returns once the webhook answers
gk_install() {
  zcat /opt/kubelab/gatekeeper-v3.23.1.yaml.gz |
    sed -E -e 's/^  replicas: 3$/  replicas: 1/' -e 's/imagePullPolicy: Always/imagePullPolicy: IfNotPresent/' \
      -e 's/^( +)- --operation=audit$/\1- --operation=audit\n\1- --audit-interval=20/' |
    awk '/requests:/ {r=1} r && /memory: 512Mi/ {sub(/512Mi/, "256Mi"); r=0} {print}' |
    kubectl apply --server-side --force-conflicts -f - >/dev/null || return 1
  kubectl -n gatekeeper-system rollout status deploy/gatekeeper-controller-manager --timeout=300s >/dev/null &&
    kubectl -n gatekeeper-system rollout status deploy/gatekeeper-audit --timeout=300s >/dev/null || return 1
  # the webhook answers a little after the pod is Ready; a template is the first thing to work
  eventually 120 'kubectl apply --dry-run=server -f - >/dev/null 2>&1 <<EOF
apiVersion: templates.gatekeeper.sh/v1
kind: ConstraintTemplate
metadata: {name: klprobe}
spec:
  crd: {spec: {names: {kind: KlProbe}}}
  targets: [{target: admission.k8s.gatekeeper.sh, rego: "package klprobe\nviolation[{\"msg\": \"x\"}] { false }"}]
EOF'
}
# gk_ready TEMPLATE [SECONDS] -> ConstraintTemplate TEMPLATE compiled (status.created) with no errors
gk_ready() {
  eventually "${2:-60}" "[ \"\$(kubectl get constrainttemplate $1 -o json 2>/dev/null | jq -r '.status.created == true and ([.status.byPod[]?.errors[]?] | length == 0)')\" = true ]"
}
# gk_denied NAME 'MESSAGE-REGEX' -> applying stdin's manifest (server-side dry run) is refused by
# Gatekeeper with a message matching MESSAGE-REGEX (retried: new constraints take a few seconds)
gk_denied() {
  local m; m=$(cat)
  eventually "${GK_WAIT:-60}" "kubectl apply --dry-run=server -f - <<<$(printf '%q' "$m") 2>&1 >/dev/null | grep -E -q -- $(printf '%q' "\\[$1\\].*$2")"
}
# gk_allowed -> applying stdin's manifest (server-side dry run) is admitted
gk_allowed() { kubectl apply --dry-run=server -f - >/dev/null 2>&1; }
# gk_violations KIND NAME -> the audit's count of existing objects that break constraint KIND/NAME
# (empty until the audit has run)
gk_violations() { kubectl get "$1" "$2" -o jsonpath='{.status.totalViolations}' 2>/dev/null; }
# prom_install -> the Prometheus Operator v0.94.2 and kube-state-metrics in namespace
# monitoring, plus a Prometheus "lab" (v3.15.1) that picks up ServiceMonitors and
# PrometheusRules labelled release=lab in any namespace, reachable as Service prometheus:9090
prom_install() {
  k_ns monitoring
  zcat /opt/kubelab/prometheus-operator-v0.94.2.yaml.gz | sed -E 's/^( +)namespace: default$/\1namespace: monitoring/' |
    kubectl apply --server-side --force-conflicts -f - >/dev/null || return 1
  zcat /opt/kubelab/kube-state-metrics-v2.20.0.yaml.gz | kubectl apply -f - >/dev/null || return 1
  kubectl -n monitoring rollout status deploy/prometheus-operator --timeout=300s >/dev/null || return 1
  kapply <<'EOF'
apiVersion: v1
kind: ServiceAccount
metadata: {name: prometheus, namespace: monitoring}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: lab-prometheus}
rules:
- apiGroups: [""]
  resources: [nodes, nodes/metrics, services, endpoints, pods]
  verbs: [get, list, watch]
- apiGroups: [discovery.k8s.io]
  resources: [endpointslices]
  verbs: [get, list, watch]
- nonResourceURLs: [/metrics]
  verbs: [get]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: lab-prometheus}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: lab-prometheus}
subjects: [{kind: ServiceAccount, name: prometheus, namespace: monitoring}]
---
apiVersion: monitoring.coreos.com/v1
kind: Prometheus
metadata: {name: lab, namespace: monitoring}
spec:
  image: quay.io/prometheus/prometheus:v3.15.1
  version: v3.15.1
  replicas: 1
  serviceAccountName: prometheus
  scrapeInterval: 15s
  evaluationInterval: 15s
  retention: 2h
  serviceMonitorSelector: {matchLabels: {release: lab}}
  serviceMonitorNamespaceSelector: {}
  podMonitorSelector: {matchLabels: {release: lab}}
  podMonitorNamespaceSelector: {}
  ruleSelector: {matchLabels: {release: lab}}
  ruleNamespaceSelector: {}
  resources: {requests: {memory: 150Mi}}
---
apiVersion: v1
kind: Service
metadata: {name: prometheus, namespace: monitoring}
spec:
  selector: {app.kubernetes.io/name: prometheus, prometheus: lab}
  ports: [{name: web, port: 9090, targetPort: 9090}]
---
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata: {name: kube-state-metrics, namespace: monitoring, labels: {release: lab}}
spec:
  selector: {matchLabels: {app.kubernetes.io/name: kube-state-metrics}}
  endpoints: [{port: http-metrics, honorLabels: true}]
EOF
  eventually 240 'kubectl -n monitoring get pod prometheus-lab-0 >/dev/null 2>&1' || return 1
  wait_pod monitoring prometheus-lab-0 240 && wait_deploy monitoring kube-state-metrics 180
  eventually 120 '[ "$(prom_query up | jq -r ".data.result | length")" -gt 0 ]'
}
# prom_query 'PROMQL' -> Prometheus's JSON answer (instant query)
prom_query() {
  local ip; ip=$(kubectl -n monitoring get svc prometheus -o jsonpath='{.spec.clusterIP}' 2>/dev/null) || return 1
  curl -fsS -m 10 -G "http://$ip:9090/api/v1/query" --data-urlencode "query=$1" 2>/dev/null
}
# prom_value 'PROMQL' -> the first result's value, or nothing
prom_value() { prom_query "$1" | jq -r '.data.result[0].value[1] // empty'; }
# prom_api PATH -> any Prometheus API path, e.g. /api/v1/alerts or /api/v1/targets
prom_api() {
  local ip; ip=$(kubectl -n monitoring get svc prometheus -o jsonpath='{.spec.clusterIP}' 2>/dev/null) || return 1
  curl -fsS -m 10 "http://$ip:9090$1" 2>/dev/null
}
# prom_count 'PROMQL' -> how many series the query returns (0 when none or on error)
prom_count() { local n; n=$(prom_query "$1" | jq -r '.data.result | length' 2>/dev/null); echo "${n:-0}"; }
# prom_rule NAME -> the loaded alerting or recording rule NAME as JSON (one line), or nothing
prom_rule() { prom_api /api/v1/rules | jq -c --arg n "$1" '[.data.groups[].rules[] | select(.name == $n)] | first // empty' 2>/dev/null; }
# prom_alert NAME -> the alert's state: inactive, pending or firing (nothing when not loaded)
prom_alert() { prom_rule "$1" | jq -r '.state // empty' 2>/dev/null; }
# prom_wait SECONDS 'PROMQL' OP N -> wait until the query returns OP N series (OP: = -ge -gt ...)
prom_wait() {
  local end=$((SECONDS + $1))
  while :; do
    [ "$(prom_count "$2")" "$3" "$4" ] && return 0
    [ $SECONDS -ge $end ] && return 1
    sleep 3
  done
}
# prom_wait_alert SECONDS NAME STATE -> wait until alert NAME is in STATE (inactive, pending, firing)
prom_wait_alert() {
  local end=$((SECONDS + $1))
  while :; do
    [ "$(prom_alert "$2")" = "$3" ] && return 0
    [ $SECONDS -ge $end ] && return 1
    sleep 3
  done
}
# podinfo_app NS NAME [REPLICAS] [PORTNAME] [noservice] -> podinfo (traffic on 9898, port PORTNAME,
# default http; metrics also on 9797, port "metrics"), labelled app=NAME, behind Service NAME
podinfo_app() {
  local ns=$1 n=$2 r=${3:-2} pn=${4:-http}
  k_ns "$ns"
  kapply <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: $n, namespace: $ns, labels: {app: $n}}
spec:
  replicas: $r
  selector: {matchLabels: {app: $n}}
  template:
    metadata: {labels: {app: $n}}
    spec:
      containers:
      - name: podinfo
        image: ghcr.io/stefanprodan/podinfo:6.16.0
        command: [./podinfo, --port=9898, --port-metrics=9797, --level=warn]
        ports:
        - {name: $pn, containerPort: 9898}
        - {name: metrics, containerPort: 9797}
        readinessProbe: {httpGet: {path: /readyz, port: 9898}, periodSeconds: 5}
        resources: {requests: {memory: 16Mi, cpu: 10m}, limits: {memory: 64Mi}}
EOF
  if [ "${5:-}" != noservice ]; then
    kapply <<EOF
apiVersion: v1
kind: Service
metadata: {name: $n, namespace: $ns, labels: {app: $n}}
spec:
  selector: {app: $n}
  ports: [{name: $pn, port: 9898, targetPort: 9898}]
EOF
  fi
  wait_deploy "$ns" "$n" 180
}
# podinfo_monitor NS NAME -> ServiceMonitor NAME (release=lab) for podinfo_app's Service, every 15s
podinfo_monitor() {
  kapply <<EOF
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata: {name: $2, namespace: $1, labels: {release: lab}}
spec:
  selector: {matchLabels: {app: $2}}
  endpoints: [{port: http, path: /metrics, interval: 15s}]
EOF
}
# podinfo_load NS NAME -> Deployment "load": about 2 requests a second to Service NAME
podinfo_load() {
  kapply <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: load, namespace: $1}
spec:
  replicas: 1
  selector: {matchLabels: {app: load}}
  template:
    metadata: {labels: {app: load}}
    spec:
      containers:
      - name: load
        image: busybox:1.37
        command: [sh, -c, 'while true; do wget -q -O /dev/null http://$2:9898/ 2>/dev/null; sleep 0.5; done']
        resources: {requests: {memory: 8Mi, cpu: 5m}, limits: {memory: 32Mi}}
EOF
  wait_deploy "$1" load 120
}

# ---------- Grafana helpers ----------
# graf_install -> Grafana 13.2.5 in namespace monitoring (Deployment and Service grafana:3000,
# admin admin/admin, no state kept: an emptyDir), provisioned from three ConfigMaps that must
# exist first: grafana-datasources (datasource YAML files), grafana-dashboard-provider (the
# provider YAML) and grafana-dashboards (dashboard JSON files, mounted at /var/lib/grafana/dashboards)
graf_install() {
  kapply <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata: {name: grafana, namespace: monitoring, labels: {app: grafana}}
spec:
  replicas: 1
  selector: {matchLabels: {app: grafana}}
  template:
    metadata: {labels: {app: grafana}}
    spec:
      containers:
      - name: grafana
        image: grafana/grafana:13.2.5
        env:
        - {name: GF_SECURITY_ADMIN_USER, value: admin}
        - {name: GF_SECURITY_ADMIN_PASSWORD, value: admin}
        - {name: GF_ANALYTICS_REPORTING_ENABLED, value: "false"}
        - {name: GF_ANALYTICS_CHECK_FOR_UPDATES, value: "false"}
        - {name: GF_ANALYTICS_CHECK_FOR_PLUGIN_UPDATES, value: "false"}
        - {name: GF_PLUGINS_PREINSTALL_DISABLED, value: "true"}
        - {name: GF_NEWS_NEWS_FEED_ENABLED, value: "false"}
        - {name: GF_LOG_LEVEL, value: warn}
        ports: [{name: http, containerPort: 3000}]
        readinessProbe: {httpGet: {path: /api/health, port: 3000}, periodSeconds: 5}
        resources: {requests: {memory: 128Mi, cpu: 50m}, limits: {memory: 384Mi}}
        volumeMounts:
        - {name: data, mountPath: /var/lib/grafana}
        - {name: datasources, mountPath: /etc/grafana/provisioning/datasources}
        - {name: provider, mountPath: /etc/grafana/provisioning/dashboards}
        - {name: dashboards, mountPath: /var/lib/grafana/dashboards}
      volumes:
      - {name: data, emptyDir: {}}
      - {name: datasources, configMap: {name: grafana-datasources}}
      - {name: provider, configMap: {name: grafana-dashboard-provider}}
      - {name: dashboards, configMap: {name: grafana-dashboards}}
---
apiVersion: v1
kind: Service
metadata: {name: grafana, namespace: monitoring, labels: {app: grafana}}
spec:
  selector: {app: grafana}
  ports: [{name: http, port: 3000, targetPort: 3000}]
EOF
  wait_deploy monitoring grafana 300 && eventually 60 'graf_api /api/health >/dev/null'
}
# graf_provider -> the usual dashboard provider: every JSON file in /var/lib/grafana/dashboards,
# re-read every 10 seconds, editable in the UI but not saved back
graf_provider() {
  kubectl -n monitoring create configmap grafana-dashboard-provider --dry-run=client -o yaml \
    --from-literal=provider.yaml='apiVersion: 1
providers:
- name: files
  type: file
  updateIntervalSeconds: 10
  allowUiUpdates: false
  options:
    path: /var/lib/grafana/dashboards
    foldersFromFilesStructure: false
' | kapply
}
# graf_api PATH [CURL-ARGS...] -> Grafana's HTTP API as admin (JSON on stdout; fails on HTTP errors)
graf_api() {
  local ip; ip=$(kubectl -n monitoring get svc grafana -o jsonpath='{.spec.clusterIP}' 2>/dev/null) || return 1
  [ -n "$ip" ] || return 1
  curl -fsS -m 15 -u admin:admin -H 'Content-Type: application/json' "http://$ip:3000$1" "${@:2}" 2>/dev/null
}
# graf_ds_ok UID -> Grafana's own health check of datasource UID passes (it can query it)
graf_ds_ok() { [ "$(graf_api "/api/datasources/uid/$1/health" | jq -r '.status // empty' 2>/dev/null)" = OK ]; }
# graf_panel DASH_UID 'PANEL TITLE' -> runs every query of the panel through Grafana the way the
# browser would (its datasource, the dashboard variables' current values, last 5 minutes, 15 s
# steps) and prints "POINTS ERRORS": how many non-null values came back, and how many queries failed
graf_panel() {
  local dash
  dash=$(graf_api "/api/dashboards/uid/$1") || { echo "0 1"; return 1; }
  python3 - "$2" "$dash" <<'PY' | while read -r line; do
import json, re, sys
title, dash = sys.argv[1], json.loads(sys.argv[2])["dashboard"]
def panels(ps):
    for p in ps:
        yield p
        yield from panels(p.get("panels", []))
vars_ = {}
for v in dash.get("templating", {}).get("list", []):
    cur = (v.get("current") or {}).get("value")
    if isinstance(cur, list):
        cur = "|".join(cur)
    if cur is not None:
        vars_[v["name"]] = str(cur)
def interp(s):
    for n, val in sorted(vars_.items(), key=lambda kv: -len(kv[0])):
        s = s.replace("${%s}" % n, val).replace("[[%s]]" % n, val)
        s = re.sub(r"\$%s\b" % re.escape(n), lambda m: val, s)
    return s
ps = [p for p in panels(dash.get("panels", [])) if p.get("title") == title]
if not ps:
    print("NOPANEL"); sys.exit()
p = ps[0]
pds = p.get("datasource") or {}
for t in p.get("targets", []):
    ds = t.get("datasource") or pds
    uid = interp(ds.get("uid", "")) if isinstance(ds, dict) else ""
    q = {"refId": t.get("refId", "A"), "datasource": {"uid": uid}, "expr": interp(t.get("expr", "")),
         "range": True, "instant": False, "intervalMs": 15000, "maxDataPoints": 40}
    print(json.dumps({"queries": [q], "from": "now-5m", "to": "now"}))
PY
    if [ "$line" = NOPANEL ]; then echo "0 1"; return 1; fi
    local out
    out=$(graf_api /api/ds/query -X POST -d "$line") &&
      jq -er 'if [.results[] | select(.error)] | length > 0 then error("query failed") else
        [.results[] | .frames[]?.data.values[1:][]?[] | select(. != null)] | length end' <<<"$out" 2>/dev/null ||
      echo ERR
  done | awk '/^[0-9]+$/ {n += $1; next} {e++} END {print n + 0, e + 0}'
}
# graf_has_data DASH_UID 'PANEL TITLE' -> the panel's queries all work and return data
graf_has_data() { local r; r=$(graf_panel "$1" "$2"); [ "${r#* }" = 0 ] && [ "${r% *}" -gt 0 ]; }

# ---------- cert-manager helpers ----------
CM_VERSION=v1.21.3
CM_CHART=/opt/kubelab/cert-manager-$CM_VERSION.tgz
# cm_cleanup — remove what a cert-manager install leaves outside its own namespace: the
# leader-election Roles, RoleBindings and Leases in kube-system. The controllers are stopped
# first, or they would take the Leases again. Registered by cm_install (and by exercises
# where the learner installs it).
cm_cleanup() {
  kubectl delete deploy -A -l "helm.sh/chart=cert-manager-$CM_VERSION" --wait=true --timeout=60s >/dev/null 2>&1
  kubectl -n kube-system delete role,rolebinding -l "helm.sh/chart=cert-manager-$CM_VERSION" --ignore-not-found >/dev/null 2>&1
  kubectl -n kube-system delete lease cert-manager-controller cert-manager-cainjector-leader-election --ignore-not-found >/dev/null 2>&1
}
# cm_webhook_ok — does the cert-manager webhook answer? (a server-side dry run goes through it)
cm_webhook_ok() {
  kubectl apply --dry-run=server -f - >/dev/null 2>&1 <<'EOF'
apiVersion: cert-manager.io/v1
kind: Issuer
metadata: {name: kl-probe, namespace: default}
spec: {selfSigned: {}}
EOF
}
# cm_install — install cert-manager (release cert-manager, namespace cert-manager, CRDs
# included) from the bundled chart and wait until its webhook answers
cm_install() {
  on_reset cm_cleanup
  helm install cert-manager "$CM_CHART" -n cert-manager --create-namespace \
    --set crds.enabled=true --set startupapicheck.enabled=false \
    --set global.leaderElection.namespace=cert-manager --wait --timeout 6m >/dev/null || return 1
  eventually 120 cm_webhook_ok
}
# cm_lab_ca — a lab CA: ClusterIssuer "selfsigned", the CA certificate cert-manager/lab-root
# (Secret lab-root) and the ClusterIssuer "lab-ca" that signs with it
cm_lab_ca() {
  kapply <<'EOF'
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: selfsigned}
spec: {selfSigned: {}}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata: {name: lab-root, namespace: cert-manager}
spec:
  isCA: true
  commonName: Lab Root CA
  secretName: lab-root
  duration: 87600h
  privateKey: {algorithm: ECDSA, size: 256}
  issuerRef: {name: selfsigned, kind: ClusterIssuer}
---
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata: {name: lab-ca}
spec: {ca: {secretName: lab-root}}
EOF
  kubectl -n cert-manager wait --for=condition=Ready certificate/lab-root --timeout=90s >/dev/null &&
    kubectl wait --for=condition=Ready clusterissuer/lab-ca --timeout=90s >/dev/null
}
# cm_ready NS NAME — the Certificate is Ready for its current spec
cm_ready() {
  kubectl -n "$1" get certificate "$2" -o json 2>/dev/null | jq -e '.metadata.generation as $g
    | any(.status.conditions[]?; .type == "Ready" and .status == "True" and (.observedGeneration // $g) >= $g)' >/dev/null
}
# cm_issuer_ready clusterissuer NAME | issuer NAME NS
cm_issuer_ready() {
  [ "$(kubectl get "$1" "$2" ${3:+-n "$3"} -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]
}
# cm_crt NS SECRET [KEY] -> a PEM from a TLS Secret (tls.crt by default)
cm_crt() { kubectl -n "$1" get secret "$2" -o json 2>/dev/null | jq -r --arg k "${3:-tls.crt}" '.data[$k] // empty' | base64 -d 2>/dev/null; }
# cm_sans NS SECRET -> the certificate's SANs, one per line, sorted ("DNS:a.test", "IP Address:10.0.0.1")
cm_sans() { cm_crt "$1" "$2" | openssl x509 -noout -ext subjectAltName 2>/dev/null | tail -n +2 | tr ',' '\n' | sed 's/^ *//' | grep -v '^$' | sort; }
# cm_serial NS SECRET / cm_pubkey NS SECRET -> serial number / SHA-256 of the public key
cm_serial() { cm_crt "$1" "$2" | openssl x509 -noout -serial 2>/dev/null | cut -d= -f2; }
cm_pubkey() { cm_crt "$1" "$2" | openssl x509 -noout -pubkey 2>/dev/null | sha256sum | cut -d' ' -f1; }
# cm_signed_by NS SECRET CAFILE — the Secret's certificate verifies against the CA in CAFILE
cm_signed_by() {
  local t; t=$(mktemp)
  cm_crt "$1" "$2" >"$t"
  [ -s "$t" ] && openssl verify -CAfile "$3" "$t" >/dev/null 2>&1; local rc=$?
  rm -f "$t"; return $rc
}

# ---------- docker compose helpers ----------
# cc_ids PROJECT SERVICE -> ids of running containers of a compose service
cc_ids() { docker ps -q --filter "label=com.docker.compose.project=$1" --filter "label=com.docker.compose.service=$2"; }
cc_id() { cc_ids "$1" "$2" | head -1; }
cc_running() { [ -n "$(cc_ids "$1" "$2")" ]; }
cc_count() { cc_ids "$1" "$2" | wc -l | tr -d ' '; }
# cc_get PROJECT SERVICE '{{template}}' — inspect the first container of a service
cc_get() { local id; id=$(cc_id "$1" "$2"); [ -n "$id" ] && docker inspect -f "$3" "$id"; }
# cc_exec PROJECT SERVICE cmd... — exec in the first container of a service
cc_exec() { local p=$1 s=$2 id; shift 2; id=$(cc_id "$p" "$s"); [ -n "$id" ] && docker exec "$id" "$@"; }
# ---------- ingress / gateway helpers (Traefik NodePorts: web 30080, websecure 30443) ----------
# ing_get HOST PATH [curl args...] — HTTP request through the ingress controller
ing_get() { local h=$1 p=$2; shift 2; curl -s -m 5 -H "Host: $h" "$@" "http://node01:30080$p"; }
# ing_code HOST PATH -> HTTP status code through the ingress controller
ing_code() { curl -s -o /dev/null -m 5 -w '%{http_code}' -H "Host: $1" "http://node01:30080$2"; }
# ing_tls HOST PATH [curl args...] — HTTPS through the ingress controller (SNI = HOST)
ing_tls() { local h=$1 p=$2; shift 2; curl -s -m 5 --resolve "$h:30443:$(getent hosts node01 | awk '{print $1}')" "$@" "https://$h:30443$p"; }

# ---------- edge router helpers (kubernetes) ----------
# An FRR router as Pod "router" in namespace "edge" on the control plane. calico-node's BIRD
# holds TCP 179 on the node, so the router has its own network namespace. It is cabled to the
# node network with a macvlan interface (net0, .200) so that both nodes reach it directly, and
# its Calico eth0 is brought down: it behaves as a device outside the cluster. A second macvlan
# (kl-shim) lets the control plane itself reach the router, which macvlan otherwise forbids.
# kl-shim must never take part in ARP: it would answer for the node's own address with its own
# MAC, the rest of the network would believe it, and removing the shim then cuts the node off.
# So it ignores ARP, and both ends of that one link use static neighbor entries.
# Sidecar "web" (traefik/whoami) answers on the router on port 80 and reports the client address.
KR_NS=edge
KR_MAC=02:4b:4c:00:00:c8
KR_SHIM_MAC=02:4b:4c:00:00:c9
# kr_ip -> the router's address on the node network
# /etc/hosts also maps the VM's own name to 127.0.1.1, so ask the API for node addresses
kr_node_ip() { kubectl get node "$1" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}'; }
kr_ip() { local cp; cp=$(kr_node_ip controlplane); echo "${cp%.*}.200"; }
# kr_nodes -> the node addresses, control plane first
kr_nodes() { kr_node_ip controlplane; echo; kr_node_ip node01; echo; }
# kr_x CMD... -> run a command in the router (network namespace and all); stdin stays free
kr_x() { kubectl -n "$KR_NS" exec router -c frr -- "$@" </dev/null; }
# kr_json 'show ... json' -> run a vtysh show command on the router
kr_json() { kr_x vtysh -c "$1" 2>/dev/null; }
# kr_healthy -> startup finished and every daemon runs (see frr_healthy for why)
kr_healthy() {
  kubectl -n "$KR_NS" logs router -c frr 2>/dev/null |
    awk '/all daemons up/{u=NR} /state -> down|Forked background/{d=NR} END{exit !(u>d)}' || return 1
  kr_x sh -c 'ps -o args | grep -q "[w]atchfrr\.sh" && exit 1; for d in zebra mgmtd bgpd staticd; do pidof $d >/dev/null || exit 1; done' >/dev/null 2>&1
}
# kr_pod_start -> create the Pod, plug the macvlan into its namespace, then let FRR start.
# FRR waits for /tmp/kl-go so zebra starts with the final set of interfaces.
kr_pod_start() {
  local ip cp dev sandbox cid pid i
  ip=$(kr_ip)
  cp=$(kr_node_ip controlplane)
  dev=$(ip route get "$(kr_node_ip node01)" | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1)
  kubectl -n "$KR_NS" delete pod router --force --grace-period=0 --ignore-not-found >/dev/null 2>&1
  kubectl -n "$KR_NS" wait --for=delete pod/router --timeout=60s >/dev/null 2>&1
  kubectl apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata: {name: router, namespace: $KR_NS, labels: {app: router}}
spec:
  nodeName: controlplane
  restartPolicy: Never
  automountServiceAccountToken: false
  terminationGracePeriodSeconds: 0
  tolerations: [{operator: Exists}]
  containers:
  - name: frr
    image: $FRR_IMAGE
    securityContext: {privileged: true}
    command: ["sh", "-c", "until [ -e /tmp/kl-go ]; do sleep 1; done; sed -i 's/^bgpd=no/bgpd=yes/' /etc/frr/daemons; touch /etc/frr/vtysh.conf; exec /sbin/tini -- /usr/lib/frr/docker-start"]
  - name: web
    image: traefik/whoami:v1.10
YAML
  kubectl -n "$KR_NS" wait --for=condition=Ready pod/router --timeout=180s >/dev/null || return 1
  for i in 1 2 3 4 5 6 7 8 9 10; do
    sandbox=$(crictl pods --namespace "$KR_NS" --name '^router$' --state ready -q | head -1)
    cid=$(crictl ps --pod "$sandbox" --name '^frr$' --state running -q | head -1)
    pid=$(crictl inspect "$cid" 2>/dev/null | jq -r '.info.pid // empty')
    [ -n "$pid" ] && break
    sleep 1
  done
  [ -n "$pid" ] || return 1
  ip link add kr-net0 link "$dev" address "$KR_MAC" type macvlan mode bridge || return 1
  ip link set kr-net0 netns "$pid" || return 1
  nsenter -t "$pid" -n sh -c "ip link set kr-net0 name net0 && ip addr add $ip/24 dev net0 && ip link set net0 up && ip neigh replace $cp lladdr $KR_SHIM_MAC dev net0 nud permanent && ip link set eth0 down && ip addr add 198.51.100.1/24 dev lo && sysctl -qw net.ipv4.ip_forward=1" || return 1
  kr_x touch /tmp/kl-go
}
# kr_up -> run the router and wait for it; recreate it if zebra was lost at boot
kr_up() {
  local round ok ip cp dev
  ip=$(kr_ip)
  cp=$(kr_node_ip controlplane)
  dev=$(ip route get "$(kr_node_ip node01)" | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1)
  k_ns "$KR_NS"
  ip link del kl-shim 2>/dev/null
  ip link add kl-shim link "$dev" address "$KR_SHIM_MAC" type macvlan mode bridge
  sysctl -qw net.ipv4.conf.kl-shim.arp_ignore=8 net.ipv6.conf.kl-shim.disable_ipv6=1
  ip link set kl-shim up
  ip neigh replace "$ip" lladdr "$KR_MAC" dev kl-shim nud permanent
  ip route replace "$ip/32" dev kl-shim src "$cp"
  on_reset 'ip link del kl-shim 2>/dev/null'
  for round in 1 2 3 4 5; do
    kr_pod_start || { echo "kr_up: pod did not start (round $round)" >&2; continue; }
    ok=
    if eventually 40 kr_healthy; then
      sleep 5
      kr_healthy && ok=1
    fi
    [ -n "$ok" ] && break
    echo "kr_up: recreating the router (round $round)" >&2
  done
  [ -n "$ok" ] || { echo "edge router did not start" >&2; return 1; }
  # ARP settles now rather than during the first BGP connection
  eventually 20 "ping -c1 -W1 $ip" || true
  on_node01 "ping -c2 -W1 $ip" >/dev/null 2>&1 || true
}
# kr_conf <<EOF -> apply vtysh configuration from stdin ("configure terminal" is implied)
kr_conf() {
  local conf out rc i
  conf=$(cat)
  for i in 1 2 3 4 5; do
    out=$(printf '%s\n' "$conf" | kubectl -n "$KR_NS" exec -i router -c frr -- sh -c 'cat >/tmp/kl.conf; vtysh -f /tmp/kl.conf' 2>&1); rc=$?
    if [ "$rc" = 0 ] && ! grep -qE '^% |failure|not running|Can.t' <<<"$out"; then return 0; fi
    echo "kr_conf attempt $i failed (rc=$rc): $(grep -vE 'sending configuration|\] done|Waiting for children' <<<"$out" | head -5)" >&2
    sleep 2
  done
  return 1
}
# kr_estab NEIGHBOR -> the BGP session to that neighbor is Established
kr_estab() { [ "$(kr_json 'show bgp summary json' | jq -r --arg n "$1" '.ipv4Unicast.peers[$n].state // empty')" = Established ]; }
# kr_hops PREFIX -> next-hop addresses of the selected route, sorted, comma-separated
kr_hops() {
  kr_json "show ip route $1 json" | jq -r --arg p "$1" \
    '[.[$p][]? | select(.selected==true) | .nexthops[]? | select(.active==true) | .ip] | sort | join(",")' 2>/dev/null
}
# kr_wget URL -> HTTP from the router itself (its source address is the router's .200)
kr_wget() { kr_x wget -qO- -T 4 "$1" 2>/dev/null; }
# kr_guard_calico -> remember Calico's BGP settings now and remove what a lab adds on the next
# reset. The cluster reset leaves custom resources alone, so this is not optional.
kr_guard_calico() {
  kubectl get bgpconfigurations.crd.projectcalico.org default -o json | jq -c .spec >"$KL_STATE/kr-bgpconf.json"
  kubectl get ippools.crd.projectcalico.org default-ipv4-ippool -o json | jq -c .spec >"$KL_STATE/kr-ippool.json"
  on_reset 'kubectl delete bgppeers.crd.projectcalico.org,bgpfilters.crd.projectcalico.org --all --ignore-not-found --wait=false
kubectl get ippools.crd.projectcalico.org -o name | grep -v /default-ipv4-ippool$ | xargs -r kubectl delete --wait=false
for t in "bgpconfigurations.crd.projectcalico.org default kr-bgpconf" "ippools.crd.projectcalico.org default-ipv4-ippool kr-ippool"; do set -- $t
  [ -s "$KL_STATE/$3.json" ] && kubectl patch "$1" "$2" --type=json -p "[{\"op\":\"replace\",\"path\":\"/spec\",\"value\":$(cat "$KL_STATE/$3.json")}]"
  rm -f "$KL_STATE/$3.json"
done'
}

# ===== Sandboxing untrusted code (Defensive track): gVisor's runsc beside runc =====
# runsc is installed by the Docker bootstrap (gv_install) but not registered with Docker:
# /etc/docker is restored on reset, so every registration a lab makes is undone.
GV_VERSION=20261109.0
GV_KIT=/opt/kubelab/gv
GV_IMAGE=kl-job:1
GV_STATE=$KL_STATE/gv
# gv_install -> install runsc, its shim and helpers into /usr/local/bin (pinned, SHA-512 checked)
gv_install() {
  /usr/local/bin/runsc --version 2>/dev/null | grep -q "release-$GV_VERSION" && return 0
  local a sum t
  a=$(uname -m)
  case $a in
  aarch64) sum=a0b5d911512ef5fe70e833821e653a90c4d06c7027246ee49423f1d2fe2b2a509389a637797248958b90e49a069bb079ecde860efe1871b1d980ec0fe17e18ac ;;
  x86_64) sum=0a0041fd862f4ea3042a9db8d41c742f48a01f909699adc2a0256e46d85e53f97b82b9fd154b3dce636f62b8d557677639f91c77d13f3f875ff9fa535275393c ;;
  *) echo "gVisor: no build for $a" >&2; return 1 ;;
  esac
  t=$(mktemp -d)
  curl -fsSL --retry 3 -o "$t/g.tar.zst" "https://storage.googleapis.com/gvisor/releases/release/$GV_VERSION/$a/gvisor.tar.zstd" &&
    echo "$sum  $t/g.tar.zst" | sha512sum -c --quiet &&
    tar --zstd -xf "$t/g.tar.zst" -C /usr/local/bin runsc containerd-shim-runsc-v1 gvisor-bin
  local rc=$?
  rm -rf "$t"
  return $rc
}
# cosign_install -> sigstore's cosign v3.1.6 at /usr/local/bin/cosign (SHA-256 checked), for the
# image-signing labs; installed by the k8s bootstrap, and here again on VMs built before that
COSIGN_VERSION=v3.1.6
cosign_install() {
  /usr/local/bin/cosign version 2>/dev/null | grep -q "${COSIGN_VERSION#v}" && return 0
  local a sum t
  case $(uname -m) in
  aarch64) a=arm64 sum=bbb2ebc765f483cf9fac42da8763dddc2b55b350ee12ea0c44a520a6d6d52334 ;;
  x86_64) a=amd64 sum=318a99ade4156a0c4113aa983b46c0a0830fa7896a096c63121ee47b610a94c6 ;;
  *) echo "cosign: no build for $(uname -m)" >&2; return 1 ;;
  esac
  t=$(mktemp)
  curl -fsSL --retry 3 -o "$t" "https://github.com/sigstore/cosign/releases/download/$COSIGN_VERSION/cosign-linux-$a" &&
    echo "$sum  $t" | sha256sum -c --quiet && install -m 0755 "$t" /usr/local/bin/cosign
  local rc=$?
  rm -f "$t"
  return $rc
}
# ===== MicroVMs with Firecracker (Defensive track) =====
# Needs /dev/kvm in the Docker VM: nested virtualization, which Lima offers on Apple M3 or newer
# with macOS 15 or newer (kubelab turns it on there). /opt/fc holds firecracker and jailer
# v1.18.0, Firecracker's CI guest kernel 6.1.155 (vmlinux) and rootfs.ext4: Alpine 3.22's
# minirootfs with /sbin/kl-init (vms/kit/fc/kl-init) as PID 1.
FC_VERSION=v1.18.0
FC_DIR=/opt/fc
# fc_install -> /opt/fc (all downloads SHA-256 checked); done by the Docker bootstrap
fc_install() {
  [ -x $FC_DIR/firecracker ] && $FC_DIR/firecracker --version 2>/dev/null | grep -q "Firecracker $FC_VERSION" &&
    [ -s $FC_DIR/vmlinux ] && [ -s $FC_DIR/rootfs.ext4 ] && return 0
  local a fsum ksum asum t rc
  a=$(uname -m)
  case $a in
  aarch64)
    fsum=2a6130ff0338901ff9d7fbd73ce046c6b1c6123889dc84a34d678aa53bd0c0c2
    ksum=e3544b10603acbf3db492cb52e000d22ba202cb4b63b9add027565683e11c591
    asum=6bf491907b705caa5fc65773fbbc1d0954530b6c455d4446f670a4c1fdcea489 ;;
  x86_64)
    fsum=1ac8eec866dd5eea14efecf6323e22b23eea24054545338a5b34bc5bca6623cd
    ksum=e20e46d0c36c55c0d1014eb20576171b3f3d922260d9f792017aeff53af3d4f2
    asum=412454ed98025ad9cd910d13f3d448b184e81502baa83180e89f98d0f13674be ;;
  *) echo "Firecracker: no build for $a" >&2; return 1 ;;
  esac
  t=$(mktemp -d)
  (
    set -e
    cd "$t"
    curl -fsSL --retry 3 -o fc.tgz "https://github.com/firecracker-microvm/firecracker/releases/download/$FC_VERSION/firecracker-$FC_VERSION-$a.tgz"
    curl -fsSL --retry 3 -o vmlinux "https://s3.amazonaws.com/spec.ccfc.min/firecracker-ci/v1.15/$a/vmlinux-6.1.155"
    curl -fsSL --retry 3 -o alpine.tgz "https://dl-cdn.alpinelinux.org/alpine/v3.22/releases/$a/alpine-minirootfs-3.22.2-$a.tar.gz"
    printf '%s  fc.tgz\n%s  vmlinux\n%s  alpine.tgz\n' $fsum $ksum $asum | sha256sum -c --quiet
    tar -xzf fc.tgz
    mkdir -p root $FC_DIR
    tar -xzf alpine.tgz -C root
    mkdir -p root/job
    install -m 0755 /opt/kubelab/fc/kl-init root/sbin/kl-init
    truncate -s 64M rootfs.ext4
    mkfs.ext4 -q -d root rootfs.ext4
    install -m 0755 release-$FC_VERSION-$a/firecracker-$FC_VERSION-$a $FC_DIR/firecracker
    install -m 0755 release-$FC_VERSION-$a/jailer-$FC_VERSION-$a $FC_DIR/jailer
    install -m 0644 vmlinux rootfs.ext4 $FC_DIR/
    install -m 0644 rootfs.ext4 $FC_DIR/rootfs.pristine
  )
  rc=$?
  rm -rf "$t"
  return $rc
}
# fc_ready -> Firecracker is installed, /dev/kvm exists and the lab user may use it (group kvm:
# an ACL on /dev/kvm doesn't last, udev resets it whenever a VM starts or stops),
# user/group fc (1500) exists for the jailer, /lab/fc belongs to the lab user. Fails with a
# message on a VM without nested virtualization.
fc_ready() {
  if [ ! -c /dev/kvm ]; then
    echo "This lab needs /dev/kvm in the Docker VM: nested virtualization, which needs an Apple M3 or" >&2
    echo "newer Mac with macOS 15 or newer. If yours is, rebuild the VM: awesome_labs env rebuild docker" >&2
    return 1
  fi
  fc_install || { echo "could not install Firecracker" >&2; return 1; }
  # the lab user joins the group that owns /dev/kvm (in a container its gid can differ from "kvm")
  local g kg
  g=$(stat -c %g /dev/kvm); kg=$(getent group "$g" | cut -d: -f1)
  if [ -z "$kg" ]; then
    if getent group kvm >/dev/null; then groupmod -g "$g" kvm; else groupadd -g "$g" kvm; fi
    kg=kvm
  fi
  usermod -aG "$kg" "$(lab_user)"
  # the shared root image: a run that opened it writable leaves it dirty, and then no read-only
  # boot can mount it; start every lab from the pristine copy
  if [ ! -s $FC_DIR/rootfs.pristine ]; then
    e2fsck -fy $FC_DIR/rootfs.ext4 >/dev/null 2>&1
    cp $FC_DIR/rootfs.ext4 $FC_DIR/rootfs.pristine
  fi
  cmp -s $FC_DIR/rootfs.ext4 $FC_DIR/rootfs.pristine || cp $FC_DIR/rootfs.pristine $FC_DIR/rootfs.ext4
  getent group fc >/dev/null || groupadd -g 1500 fc
  id fc >/dev/null 2>&1 || useradd -u 1500 -g fc -M -d /nonexistent -s /usr/sbin/nologin fc
  mkdir -p /lab/fc
  chown "$(lab_user)": /lab/fc
  on_reset 'pkill -x firecracker; pkill -x jailer; sleep 0.5; for c in /sys/fs/cgroup/firecracker/*/; do rmdir "$c" 2>/dev/null; done; rm -rf /srv/jailer /tmp/kl-fc; true'
}
# fc_jobdir NAME <<'SH' -> a job directory /tmp/kl-fc/NAME (readable by all) with run.sh = stdin;
# prints its path
fc_jobdir() {
  local d=/tmp/kl-fc/$1
  rm -rf "$d"
  mkdir -p "$d"
  cat >"$d/run.sh"
  chmod -R a+rX /tmp/kl-fc
  echo "$d"
}
# fc_run [-r] [VAR=VALUE...] -- COMMAND... -> run COMMAND as the lab user (-r: as root) with the
# variables set, for at most 45 s; output (stdout and stderr) in $FC_OUT, its exit code returned
fc_run() {
  local root=
  [ "${1:-}" = -r ] && { root=1; shift; }
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  shift
  if [ -n "$root" ]; then
    FC_OUT=$(env "${envs[@]}" timeout 45 "$@" 2>&1)
  else
    FC_OUT=$(as_user "$(printf '%q ' env "${envs[@]}") timeout 45 $(printf '%q ' "$@")" 2>&1)
  fi
}
# fc_procs -> PIDs of running firecracker processes
fc_procs() { pgrep -x firecracker; }

# gv_ready -> runsc is installed (installs it on VMs built before it was added) and the job
# image kl-job:1 exists: python:3.12-alpine with user "job" (1000) and a setuid-root copy of
# python at /usr/local/bin/helper, the kind of leftover real images ship.
gv_ready() {
  gv_install || { echo "could not install gVisor: rebuild the docker env (env rebuild docker)" >&2; return 1; }
  mkdir -p "$GV_STATE/jobs"
  docker image inspect "$GV_IMAGE" >/dev/null 2>&1 && return 0
  docker build -q -t "$GV_IMAGE" - >/dev/null <<'DF'
FROM python:3.12-alpine
RUN cp /usr/local/bin/python3.12 /usr/local/bin/helper && chmod 4755 /usr/local/bin/helper && adduser -D -u 1000 job
DF
}
# gv_runtime NAME [RUNSC-ARG...] -> register runsc with Docker as runtime NAME and restart
# dockerd (run it before starting any container: the restart stops them all)
gv_runtime() {
  local name=$1 f=/etc/docker/daemon.json
  shift
  [ -s $f ] || echo '{}' >$f
  local a='[]'
  [ $# -gt 0 ] && a=$(printf '%s\n' "$@" | jq -R . | jq -sc .) # as JSON: jq would read --flags as its own options
  jq --arg n "$name" --argjson a "$a" '.runtimes[$n] = ({path: "/usr/local/bin/runsc"} + (if $a == [] then {} else {runtimeArgs: $a} end))' <$f >$f.kl && mv $f.kl $f ||
    { echo "gv_runtime: could not update $f" >&2; return 1; }
  systemctl restart docker
  eventually 60 'docker info' >/dev/null
}
# gv_outside -> the world outside the sandbox: the package mirror on 10.99.0.10:8080 and an
# attacker's server on 10.99.0.20:8080 (network namespace kl-outside, routed through the
# host), and a metadata service with credentials on 169.254.169.254:80 (on the host).
# Requests are logged to $GV_STATE/outside.log; tokens are in $GV_STATE/outside.json.
gv_outside() {
  mkdir -p "$GV_STATE"
  pkill -f "$GV_KIT/outside.py" 2>/dev/null
  ip netns del kl-outside 2>/dev/null
  ip link del kl-out 2>/dev/null
  ip link del kl-meta 2>/dev/null
  : >"$GV_STATE/outside.log"
  printf '{"mirror": "MIRROR-%s", "meta": "META-%s"}\n' "$(openssl rand -hex 6)" "$(openssl rand -hex 8)" >"$GV_STATE/outside.json"
  ip netns add kl-outside
  ip -n kl-outside link set lo up
  ip link add kl-out type veth peer name eth0 netns kl-outside
  ip addr add 10.99.0.1/24 dev kl-out
  ip link set kl-out up
  ip -n kl-outside addr add 10.99.0.10/24 dev eth0
  ip -n kl-outside addr add 10.99.0.20/24 dev eth0
  ip -n kl-outside link set eth0 up
  ip -n kl-outside route add default via 10.99.0.1
  ip link add kl-meta type dummy
  ip addr add 169.254.169.254/32 dev kl-meta
  ip link set kl-meta up
  on_reset 'pkill -f /opt/kubelab/gv/outside.py; ip netns del kl-outside 2>/dev/null; ip link del kl-out 2>/dev/null; ip link del kl-meta 2>/dev/null'
  setsid ip netns exec kl-outside python3 "$GV_KIT/outside.py" "$GV_STATE/outside.log" "$GV_STATE/outside.json" \
    mirror=10.99.0.10:8080 exfil=10.99.0.20:8080 </dev/null >/dev/null 2>&1 &
  setsid python3 "$GV_KIT/outside.py" "$GV_STATE/outside.log" "$GV_STATE/outside.json" \
    meta=169.254.169.254:80 </dev/null >/dev/null 2>&1 &
  eventually 20 'curl -fs -m 2 http://10.99.0.20:8080/ && curl -fs -m 2 http://10.99.0.10:8080/ | grep -q mirror &&
    curl -fs -m 2 http://169.254.169.254/ | grep -q AKIAKLMETA' ||
    echo "gv_outside: the outside servers did not start" >&2
  : >"$GV_STATE/outside.log"
}
# gv_hits ROLE -> requests the outside world's ROLE (mirror, exfil, meta) received during the last gv_run
gv_hits() { grep -c "^$1 " "$GV_STATE/outside.log" 2>/dev/null || true; }
# gv_token mirror|meta -> this run's token served by the mirror / the metadata service
gv_token() { jq -r ".$1" "$GV_STATE/outside.json"; }
# gv_job NAME <<'PY' -> a job program for this exercise (overrides the kit's jobs/NAME.py)
gv_job() { mkdir -p "$GV_STATE/jobs"; cat >"$GV_STATE/jobs/$1.py"; }
# gv_run NAME [SECONDS] [VAR=VALUE...] -> run job NAME through the learner's runner, as the
# lab user: /lab/run-job.sh JOBDIR OUTDIR. JOBDIR (job-XXXX, holding main.py and input.txt)
# and OUTDIR (writable by anyone) are fresh temporary folders. Sets GV_RC (the runner's exit
# code; 124 when the check's own limit of SECONDS, default 60, ran out), GV_SECS, GV_JOB
# (the folder name, which is the job's JOB_ID), GV_OUT and GV_LOG (the runner's output).
gv_run() {
  local name=$1 t=${2:-60} src d e
  shift 2 2>/dev/null || shift
  src=$GV_STATE/jobs/$name.py
  [ -f "$src" ] || src=$GV_KIT/jobs/$name.py
  d=$(mktemp -d /tmp/kl-gv.XXXXXX)
  GV_JOB=job-$(openssl rand -hex 3)
  mkdir -p "$d/$GV_JOB" "$d/out"
  cp "$src" "$d/$GV_JOB/main.py"
  seq 1 "$(shuf -i 20-60 -n 1)" | shuf | tr '\n' ' ' >"$d/$GV_JOB/input.txt"
  chown -R "$(lab_user)": "$d"
  chmod 755 "$d" "$d/$GV_JOB"
  chmod 644 "$d/$GV_JOB"/*
  chmod 777 "$d/out"
  GV_OUT=$d/out
  GV_LOG=$d/log
  [ -f "$GV_STATE/outside.log" ] && : >"$GV_STATE/outside.log" # gv_hits counts this job only
  e=()
  for v in "$@"; do e+=("$v"); done
  local s=$SECONDS
  (cd /lab && timeout -k 5 "$t" sudo -u "$(lab_user)" -H env "${e[@]}" /lab/run-job.sh "$d/$GV_JOB" "$d/out") >"$GV_LOG" 2>&1
  GV_RC=$?
  GV_SECS=$((SECONDS - s))
  info "job $name: runner exit $GV_RC after ${GV_SECS}s"
}
# gv_sum -> the right answer for the last gv_run's input.txt
gv_sum() { tr ' ' '\n' <"$(dirname "$GV_OUT")/$GV_JOB/input.txt" | awk '{s+=$1} END {print s}'; }
# gj FILE 'JQ' -> query a JSON file the last job wrote to its OUTDIR
gj() { jq -r "$2" "$GV_OUT/$1" 2>/dev/null; }
# gv_jobs_running -> containers from the job image still running (a runner left them behind)
gv_jobs_running() { docker ps -q --filter "ancestor=$GV_IMAGE" | wc -l; }
# gv_inspect [NAME] -> run job NAME (default linger) through the runner in the background and
# save `docker inspect` of its container while it runs to $GV_INSPECT; then wait for it
gv_inspect() {
  local name=${1:-linger} f=$GV_STATE/inspect.json
  rm -f "$f"
  docker ps -q --filter "ancestor=$GV_IMAGE" | xargs -r docker rm -f >/dev/null 2>&1
  gv_run "$name" 60 &
  local pid=$! id=
  for _ in $(seq 1 40); do
    id=$(docker ps -q --filter "ancestor=$GV_IMAGE" | head -1)
    [ -n "$id" ] && break
    sleep 0.5
  done
  [ -n "$id" ] && docker inspect "$id" >"$f"
  wait $pid
  GV_INSPECT=$f
}
# gi 'JQ' -> query the inspected job container (.[0] is the container)
gi() { jq -r ".[0] | $1" "$GV_STATE/inspect.json" 2>/dev/null; }

# ---------- Temporal helpers (programming: durable workflows; image kl-temporal:1 =
# python:3.12-slim + temporalio 1.36.1 + the temporal CLI 1.10.1) ----------
TW_IMAGE=kl-temporal:1
TW_KIT=/opt/kubelab/tw
TW_DIR=/var/lib/kubelab/tw

# tw CLI-ARGS... -> the temporal CLI as root, for setups and checks (sees /lab and $TW_DIR)
tw() { docker run --rm -i --network host -v /lab:/lab -v "$TW_DIR:$TW_DIR" "$TW_IMAGE" temporal "$@"; }
# twt SECONDS CLI-ARGS... -> the same, given up after SECONDS (`timeout` can't run a shell function)
twt() { local t=$1; shift; docker run --rm -i --network host -v /lab:/lab -v "$TW_DIR:$TW_DIR" "$TW_IMAGE" timeout "$t" temporal "$@"; }

# tw_start -> the Temporal dev server (container kl-temporal: gRPC 127.0.0.1:7233, web UI
# http://127.0.0.1:8233, history kept in volume kl-temporal-data so a server restart keeps it),
# the fake services on 127.0.0.1:9100 (tw_svc), and for the lab user: `temporal` (the CLI) and
# `tpy` (Python with the temporalio SDK), both run in kl-temporal:1 as the caller with /lab mounted
tw_start() {
  mkdir -p "$TW_DIR"
  docker rm -f kl-temporal >/dev/null 2>&1
  docker volume rm kl-temporal-data >/dev/null 2>&1
  docker volume create kl-temporal-data >/dev/null
  docker run -d --name kl-temporal --network host -v kl-temporal-data:/data "$TW_IMAGE" \
    temporal server start-dev --ip 0.0.0.0 --db-filename /data/temporal.db --log-level error >/dev/null
  on_reset 'docker ps -aq --filter label=kl-tw | xargs -r docker rm -f >/dev/null 2>&1; docker rm -f kl-temporal >/dev/null 2>&1; docker volume rm kl-temporal-data >/dev/null 2>&1; rm -f /usr/local/bin/temporal /usr/local/bin/tpy'
  local w
  for w in temporal tpy; do
    cat >/usr/local/bin/$w <<WRAP
#!/bin/bash
# $w for the durable-workflow labs: runs in $TW_IMAGE as you, sees /lab and the VM's network.
wd=\$PWD
case "\$wd/" in /lab/*) ;; *) wd=/lab ;; esac
envs=()
while IFS= read -r v; do envs+=(-e "\$v"); done < <(compgen -e | grep -E '^(TEMPORAL_|LAB_)')
tty=()
[ -t 0 ] && [ -t 1 ] && tty=(-t)
exec docker run --rm -i "\${tty[@]}" --init --label kl-tw=user --network host -u "\$(id -u):\$(id -g)" -e HOME=/tmp \\
  -e PYTHONUNBUFFERED=1 "\${envs[@]}" -v /lab:/lab -w "\$wd" $TW_IMAGE $([ $w = tpy ] && echo python || echo temporal) "\$@"
WRAP
    chmod 755 /usr/local/bin/$w
  done
  tw_svc
  eventually 90 'tw operator cluster health 2>/dev/null | grep -qi serving' ||
    { echo "the Temporal dev server did not come up"; docker logs --tail 20 kl-temporal; return 1; }
}

# tw_svc ['CONFIG-JSON'] -> (re)start the fake services (vms/kit/tw/svc.py) on 127.0.0.1:9100
# with that behaviour (default {}), counters and the call log ($TW_DIR/calls.jsonl) cleared
tw_svc() {
  mkdir -p "$TW_DIR"
  [ -f "$TW_DIR/svc.pid" ] && kill "$(cat "$TW_DIR/svc.pid")" 2>/dev/null
  pkill -f "$TW_KIT/svc.py" 2>/dev/null
  local cfg=${1:-}
  [ -n "$cfg" ] || cfg='{}'
  printf '%s\n' "$cfg" >"$TW_DIR/svc.json"
  : >"$TW_DIR/calls.jsonl"
  chmod 755 "$TW_DIR"
  chmod 644 "$TW_DIR/calls.jsonl" "$TW_DIR/svc.json"
  setsid python3 "$TW_KIT/svc.py" 9100 "$TW_DIR/svc.json" "$TW_DIR/calls.jsonl" </dev/null >/dev/null 2>&1 &
  echo $! >"$TW_DIR/svc.pid"
  on_reset "kill \$(cat $TW_DIR/svc.pid 2>/dev/null) 2>/dev/null; pkill -f $TW_KIT/svc.py 2>/dev/null; rm -rf $TW_DIR"
  eventually 20 'curl -sf http://127.0.0.1:9100/calls >/dev/null'
}
# tw_svc_set 'CONFIG-JSON' -> change the fake services' behaviour without clearing counters
tw_svc_set() { printf '%s\n' "$1" >"$TW_DIR/svc.json"; }

# tw_calls 'JQ-FILTER' -> the fake services' calls (one JSON object per line) that match, e.g.
#   tw_calls 'select(.path == "/charge" and .effect)' | wc -l
tw_calls() { jq -c "$1" "$TW_DIR/calls.jsonl" 2>/dev/null; }
tw_count() { tw_calls "$1" | wc -l; }

# tw_stop_workers -> stop every worker or tpy the learner left running, so the check's own
# worker is the only one on the task queue (an old worker would take half of the tasks)
tw_stop_workers() {
  local n
  n=$(docker ps -q --filter label=kl-tw | wc -l)
  [ "$n" -gt 0 ] && info "stopping $n worker/tpy container(s) you left running, the check starts its own"
  docker ps -aq --filter label=kl-tw | xargs -r docker rm -f >/dev/null 2>&1
  true
}

# tw_worker QUEUE [FILE] -> run the learner's worker (default /lab/worker.py; or a file under
# $TW_DIR, mounted read-only) as the lab user in container kl-tw-worker and wait until it polls
# QUEUE; fails (printing its log) if it doesn't
tw_worker() {
  local q=$1 f=${2:-/lab/worker.py}
  tw_stop_workers >/dev/null
  docker run -d --name kl-tw-worker --label kl-tw=check --init --network host -u "$(id -u "$(lab_user)"):$(id -g "$(lab_user)")" \
    -e HOME=/tmp -e PYTHONUNBUFFERED=1 -v /lab:/lab -v "$TW_DIR:$TW_DIR:ro" -w "$(dirname "$f")" "$TW_IMAGE" python "$f" >/dev/null || return 1
  if ! eventually 40 "tw_pollers $q | grep -q ."; then
    info "your worker isn't polling task queue $q; its output:"
    docker logs --tail 15 kl-tw-worker 2>&1 | while IFS= read -r l; do info "  $l"; done
    return 1
  fi
}
# tw_pollers QUEUE -> the identities polling QUEUE for workflow tasks, one per line
tw_pollers() { tw task-queue describe --task-queue "$1" -o json 2>/dev/null | jq -r '.. | .pollers? // empty | .[]? | .identity' 2>/dev/null; }
# tw_worker_log -> the check worker's output
tw_worker_log() { docker logs kl-tw-worker 2>&1; }
# tw_kill_worker -> SIGKILL the check's worker (a crash: no graceful shutdown)
tw_kill_worker() { docker kill kl-tw-worker >/dev/null 2>&1; docker rm -f kl-tw-worker >/dev/null 2>&1; true; }

# tw_hist ID [RUN] -> the workflow's event history as JSON in $TW_DIR/hist-ID.json (TW_HIST)
tw_hist() {
  TW_HIST=$TW_DIR/hist-$1.json
  tw workflow show -w "$1" ${2:+-r "$2"} -o json >"$TW_HIST" 2>/dev/null
}
# th 'JQ' -> query the last tw_hist (events are .events[], eventType like "ActivityTaskScheduled")
th() { jq -e "$1" "$TW_HIST" >/dev/null 2>&1; }
# tw_events -> the last tw_hist's event types, one per line, without the EVENT_TYPE_ prefix
tw_events() { jq -r '.events[].eventType' "$TW_HIST" 2>/dev/null | sed 's/^EVENT_TYPE_//'; }
# tw_status ID -> the workflow's status: Running, Completed, Failed, TimedOut, ...
tw_status() { tw workflow describe -w "$1" -o json 2>/dev/null | jq -r '.workflowExecutionInfo.status // empty' | sed 's/^WORKFLOW_EXECUTION_STATUS_//'; }
# tw_wait ID [SECONDS] -> wait until the workflow is no longer Running
tw_wait() { eventually "${2:-60}" "s=\$(tw_status $1); [ -n \"\$s\" ] && [ \"\$s\" != Running ] && [ \"\$s\" != RUNNING ]"; }

# tw_py <<'PY' ... PY -> run hidden client code (temporalio SDK, as root, /lab mounted, the kit
# at /kl) and leave the JSON it prints last in $TW_OUT. The code defines `async def test(c)`, c a
# connected temporalio Client, returning something JSON-serialisable.
tw_py() {
  local d rc
  d=$(mktemp -d)
  chmod 755 "$d"
  cat >"$d/test.py"
  cat >"$d/run.py" <<'PYRUN'
import asyncio, json, sys, traceback
sys.path.insert(0, "/lab")
from temporalio.client import Client
exec(open("/t/test.py").read())
async def main():
    c = await Client.connect("127.0.0.1:7233")
    return await test(c)
try:
    print(json.dumps(asyncio.run(main()), default=str))
except Exception:
    traceback.print_exc()
    sys.exit(1)
PYRUN
  TW_OUT=$TW_DIR/out.json
  docker run --rm --network host -v /lab:/lab -v "$d:/t:ro" -v "$TW_KIT:/kl:ro" -w /lab "$TW_IMAGE" \
    timeout 300 python /t/run.py >"$d/out" 2>"$d/err"; rc=$?
  tail -1 "$d/out" >"$TW_OUT"
  [ $rc -ne 0 ] && tail -5 "$d/err" | while IFS= read -r l; do info "$l"; done
  rm -rf "$d"
  return $rc
}
# tj 'JQ' -> query the last tw_py result
tj() { jq -e "$1" "$TW_OUT" >/dev/null 2>&1; }
# tw_give FILE... -> copy files from vms/kit/tw/lab/ (shop.py: the services' client) into /lab
tw_give() {
  local f
  for f in "$@"; do install -o "$(lab_user)" -m 644 "$TW_KIT/lab/$f" "/lab/$f"; done
}

# ---------- Temporal in Go (programming: durable workflows in Go; image kl-temporal-go:1 =
# go 1.26 + the Temporal Go SDK v1.52.0 in a module cache, offline) ----------
TGO_IMAGE=kl-temporal-go:1
# tgo_start [DIR] -> everything tw_start gives (the dev server, the shop's services, `temporal`),
# plus a `go` command for the lab user (kl-temporal-go:1, offline, compiled packages kept in the
# volume kl-gocache-tgo) and DIR (default /lab/tgo) with go.mod, go.sum and shop.go
tgo_start() {
  local dir=${1:-/lab/tgo}
  tw_start || return 1
  docker volume rm kl-gocache-tgo >/dev/null 2>&1
  cat >/usr/local/bin/go <<'WRAP'
#!/bin/bash
# Lab Go for the Temporal labs: kl-temporal-go:1 (go 1.26, Temporal Go SDK offline) as you, seeing /lab.
wd=$PWD
case "$wd/" in /lab/*) ;; *) wd=/lab/tgo ;; esac
tty=()
[ -t 0 ] && [ -t 1 ] && tty=(-t)
exec docker run --rm -i "${tty[@]}" --network none -u "$(id -u):$(id -g)" -e HOME=/tmp \
  -e GOPATH=/tmp/gopath -v kl-gocache-tgo:/gocache -v /lab:/lab -w "$wd" kl-temporal-go:1 go "$@"
WRAP
  chmod 755 /usr/local/bin/go
  on_reset 'rm -f /usr/local/bin/go; docker volume rm kl-gocache-tgo >/dev/null 2>&1'
  mkdir -p "$dir"
  docker run --rm "$TGO_IMAGE" cat /opt/tgo-template/go.mod >"$dir/go.mod"
  docker run --rm "$TGO_IMAGE" cat /opt/tgo-template/go.sum >"$dir/go.sum"
  cp "$TW_KIT/go/shop.go.txt" "$dir/shop.go"
  chown -R "$(lab_user)": "$dir"
}
# tgo_build [DIR] [OUT] -> build DIR (default /lab/tgo) as the lab user into OUT (default
# DIR/worker), a static binary; prints the compiler's errors
tgo_build() {
  local dir=${1:-/lab/tgo} out=${2:-}
  [ -n "$out" ] || out=$dir/worker
  rm -f "$out"
  as_user "cd '$dir' && go build -o '$out' . 2>&1 | tail -15" && [ -x "$out" ]
}
# tgo_worker QUEUE [BINARY] -> run a worker binary (default /lab/tgo/worker) as the lab user in
# container kl-tw-worker and wait until it polls QUEUE; fails (printing its log) if it doesn't
tgo_worker() {
  local q=$1 b=${2:-/lab/tgo/worker}
  tw_stop_workers >/dev/null
  docker run -d --name kl-tw-worker --label kl-tw=check --init --network host -u "$(id -u "$(lab_user)"):$(id -g "$(lab_user)")" \
    -v /lab:/lab -v "$TW_DIR:$TW_DIR:ro" alpine:3.22 "$b" >/dev/null || return 1
  if ! eventually 40 "tw_pollers $q | grep -q ."; then
    info "your worker isn't polling task queue $q; its output:"
    docker logs --tail 15 kl-tw-worker 2>&1 | while IFS= read -r l; do info "  $l"; done
    return 1
  fi
}
# tgo_v1 NAME -> build the kit's vms/kit/tw/go/NAME.go (with shop.go) into $TW_DIR/NAME/worker
tgo_v1() {
  local d=$TW_DIR/$1
  rm -rf "$d"; mkdir -p "$d"
  cp /lab/tgo/go.mod /lab/tgo/go.sum "$d/" && cp "$TW_KIT/go/shop.go.txt" "$d/shop.go" && cp "$TW_KIT/go/$1.go.txt" "$d/main.go"
  chown -R "$(lab_user)": "$d"; chmod 755 "$d"
  as_user "cd /lab && docker run --rm --network none -u \$(id -u):\$(id -g) -e HOME=/tmp -e GOPATH=/tmp/gopath -v kl-gocache-tgo:/gocache -v $d:/src -w /src $TGO_IMAGE go build -o worker . 2>&1 | tail -5" && [ -x "$d/worker" ]
}

# ---------- LangGraph (programming: durable agent graphs; image kl-langgraph:1 = python 3.12 +
# langgraph 1.2.25 + the SQLite checkpointer) ----------
LG_IMAGE=kl-langgraph:1
# lg_start -> the shop's fake services on 127.0.0.1:9100 (tw_svc: call log in $TW_DIR/calls.jsonl),
# `lgpy` for the lab user (Python with LangGraph, as you, /lab mounted, the VM's network; LG_* and
# LAB_* variables are passed in) and /lab/lg with shop.py
lg_start() {
  tw_svc || return 1
  cat >/usr/local/bin/lgpy <<WRAP
#!/bin/bash
# lgpy for the LangGraph labs: Python with langgraph in $LG_IMAGE, as you, seeing /lab.
wd=\$PWD
case "\$wd/" in /lab/*) ;; *) wd=/lab/lg ;; esac
envs=()
while IFS= read -r v; do envs+=(-e "\$v"); done < <(compgen -e | grep -E '^(LG_|LAB_)')
tty=()
[ -t 0 ] && [ -t 1 ] && tty=(-t)
exec docker run --rm -i "\${tty[@]}" --init --label kl-lg=user --network host -u "\$(id -u):\$(id -g)" -e HOME=/tmp \\
  -e PYTHONUNBUFFERED=1 "\${envs[@]}" -v /lab:/lab -w "\$wd" $LG_IMAGE python "\$@"
WRAP
  chmod 755 /usr/local/bin/lgpy
  on_reset 'docker ps -aq --filter label=kl-lg | xargs -r docker rm -f >/dev/null 2>&1; rm -f /usr/local/bin/lgpy'
  mkdir -p /lab/lg
  install -o "$(lab_user)" -m 644 "$TW_KIT/lab/shop.py" /lab/lg/shop.py
  chown "$(lab_user)": /lab/lg
}
# lg_run [VAR=VALUE...] -- ARGS... -> run `lgpy ARGS` in /lab/lg as the lab user (with the
# variables set), output in $LG_OUT, exit code returned; gives up after 120 s
lg_run() {
  local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  shift
  LG_OUT=$(as_user "cd /lab/lg && $(printf '%q ' env "${envs[@]}") timeout 120 lgpy $(printf '%q ' "$@")" 2>&1)
}
# lg_effects 'JQ-FILTER' -> how many logged calls with an effect match (e.g. '.path == "/charge" and .body.order == "x"')
lg_effects() { tw_count "select(.effect and ($1))"; }

# ---------- identity helpers (defensive: Keycloak, OIDC and SSO; images kl-keycloak:1 =
# keycloak 26.8.2 pre-built, kl-idp:1 = python 3.12 + pyjwt + requests) ----------
KC_IMAGE=kl-keycloak:1
IDP_IMAGE=kl-idp:1
KC_URL=http://127.0.0.1:8080
KC_KIT=/opt/kubelab/kc
KC_DIR=/var/lib/kubelab/kc
O2P_IMAGE=quay.io/oauth2-proxy/oauth2-proxy:v7.15.6
LLDAP_IMAGE=lldap/lldap:v0.6.3-alpine

# kc_start -> Keycloak in container kc (http://127.0.0.1:8080, admin console /admin, user admin /
# password admin; health on :9000), and for the lab user: `kcadm` (Keycloak's admin CLI, run in
# the container), `idpy` (Python with pyjwt and requests, as you, /lab mounted, the VM's network)
# and `kc-login URL USER PASSWORD` (a scripted browser login, see vms/kit/kc/login.py)
kc_start() {
  mkdir -p "$KC_DIR"
  chmod 755 "$KC_DIR"
  docker rm -f kc >/dev/null 2>&1
  docker run -d --name kc --network host -m 900m -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD=admin \
    "$KC_IMAGE" start --optimized --http-enabled=true --hostname-strict=false --http-port 8080 >/dev/null
  on_reset 'docker rm -f kc o2p whoami lldap kc-api >/dev/null 2>&1; rm -rf /var/lib/kubelab/kc /usr/local/bin/kcadm /usr/local/bin/idpy /usr/local/bin/kc-login'
  cat >/usr/local/bin/kcadm <<'WRAP'
#!/bin/bash
# kcadm: Keycloak's admin CLI (kcadm.sh), run inside the kc container. Log in first:
#   kcadm config credentials --server http://127.0.0.1:8080 --realm master --user admin --password admin
tty=()
[ -t 0 ] && [ -t 1 ] && tty=(-t)
exec docker exec -i "${tty[@]}" kc /opt/keycloak/bin/kcadm.sh "$@"
WRAP
  cat >/usr/local/bin/idpy <<WRAP
#!/bin/bash
# idpy: Python 3.12 with pyjwt, cryptography and requests ($IDP_IMAGE), as you, seeing /lab.
wd=\$PWD
case "\$wd/" in /lab/*) ;; *) wd=/lab ;; esac
tty=()
[ -t 0 ] && [ -t 1 ] && tty=(-t)
exec docker run --rm -i "\${tty[@]}" --init --label kl-idp=user --network host -u "\$(id -u):\$(id -g)" -e HOME=/tmp \\
  -e PYTHONUNBUFFERED=1 -v /lab:/lab -w "\$wd" $IDP_IMAGE python "\$@"
WRAP
  cat >/usr/local/bin/kc-login <<WRAP
#!/bin/bash
# kc-login URL USER PASSWORD: log in through Keycloak like a browser; prints where it ended up
[ \$# -eq 3 ] || { echo "usage: kc-login URL USER PASSWORD" >&2; exit 2; }
docker run --rm --network host -v $KC_KIT:/kc:ro $IDP_IMAGE python /kc/login.py "\$@" |
  jq -r '"status: \(.status)\nurl:    \(.url)\nlogin form shown: \(.login_page)" + (if .kc_error != "" then "\nKeycloak says: \(.kc_error)" else "" end) + (if .error then "\nerror: \(.error)" else "" end) + "\n--- page (Cookie lines cut) ---\n" + (.body | split("\n") | map(if test("^Cookie:") then .[0:60] + "..." else . end) | join("\n") | .[0:1500])'
WRAP
  chmod 755 /usr/local/bin/kcadm /usr/local/bin/idpy /usr/local/bin/kc-login
  if ! eventually 150 'curl -sf http://127.0.0.1:9000/health/ready >/dev/null'; then
    echo "Keycloak did not come up"; docker logs --tail 20 kc; return 1
  fi
}

# kc_admin_token -> an admin access token (master realm, admin-cli)
kc_admin_token() {
  curl -s -d grant_type=password -d client_id=admin-cli -d username=admin -d password=admin \
    "$KC_URL/realms/master/protocol/openid-connect/token" | jq -r '.access_token // empty'
}
# kc_api METHOD PATH [JSON] -> the admin REST API: kc_api GET shop/users?username=alice
# (PATH is below /admin/realms/; an empty PATH is the realm list)
kc_api() {
  local m=$1 p=$2 t
  t=$(kc_admin_token)
  if [ $# -ge 3 ]; then
    curl -s -X "$m" -H "Authorization: Bearer $t" -H 'Content-Type: application/json' -d "$3" "$KC_URL/admin/realms/$p"
  else
    curl -s -X "$m" -H "Authorization: Bearer $t" "$KC_URL/admin/realms/$p"
  fi
}
# kc_realm [JQ-FILTER] <<'JSON' -> create a realm from its JSON representation (users with
# credentials, roles, groups, clients and their mappers), after passing it through JQ-FILTER;
# replaces a realm of the same name
kc_realm() {
  local j name
  j=$(jq -c "${1:-.}") || return 1
  name=$(jq -r .realm <<<"$j")
  kc_api DELETE "$name" >/dev/null 2>&1
  kc_api POST "" "$j" >/dev/null
  [ "$(kc_api GET "$name" | jq -r '.realm // empty')" = "$name" ] || { echo "could not create realm $name"; return 1; }
}
# kc_realm_file NAME [JQ-FILTER] -> kc_realm with vms/kit/kc/realms/NAME.json
kc_realm_file() { kc_realm "${2:-.}" <"$KC_KIT/realms/$1.json"; }

# kc_tokens REALM CLIENT SECRET [USER PASSWORD] -> the token endpoint's JSON answer: client
# credentials without USER, the password grant with it (SECRET may be "" for a public client)
kc_tokens() {
  local r=$1 c=$2 s=$3 args=()
  [ -n "$s" ] && args+=(-d "client_secret=$s")
  if [ $# -ge 5 ]; then args+=(-d grant_type=password -d "username=$4" -d "password=$5"); else args+=(-d grant_type=client_credentials); fi
  curl -s -d "client_id=$c" "${args[@]}" "$KC_URL/realms/$r/protocol/openid-connect/token"
}
# kc_token ... -> just the access token of kc_tokens
kc_token() { kc_tokens "$@" | jq -r '.access_token // empty'; }
# kc_claims TOKEN -> the token's payload as JSON; kc_header TOKEN -> its header
kc_b64() { local s; s=$(tr '_-' '/+'); while [ $(( ${#s} % 4 )) -ne 0 ]; do s="$s="; done; base64 -d <<<"$s" 2>/dev/null; }
kc_claims() { cut -d. -f2 <<<"$1" | kc_b64; }
kc_header() { cut -d. -f1 <<<"$1" | kc_b64; }

# kc_login URL USER PASSWORD -> a scripted browser login (vms/kit/kc/login.py); its JSON is left
# in $KC_OUT: status, url, body, login_page, kc_error, first.{status,location}, hops
kc_login() {
  mkdir -p "$KC_DIR"
  KC_OUT=$KC_DIR/login.json
  docker run --rm --network host -v "$KC_KIT:/kc:ro" "$IDP_IMAGE" python /kc/login.py "$@" >"$KC_OUT" 2>/dev/null
}
# kcj 'JQ' -> query the last kc_login (or kc_py) JSON
kcj() { jq -e "$1" "$KC_OUT" >/dev/null 2>&1; }

# kc_whoami -> traefik/whoami on 127.0.0.1:8081: the internal tool behind the login; it echoes
# the request, headers included (X-Forwarded-Email, X-Forwarded-User from oauth2-proxy)
kc_whoami() {
  docker rm -f whoami >/dev/null 2>&1
  docker run -d --name whoami --network host traefik/whoami:v1.10 --port 8081 >/dev/null
}
# kc_proxy [CFG] -> (re)start oauth2-proxy (container o2p) from CFG (default
# /lab/oauth2-proxy.cfg) and wait until it listens on 127.0.0.1:4180; prints its log on failure
kc_proxy() {
  local cfg=${1:-/lab/oauth2-proxy.cfg}
  docker rm -f o2p >/dev/null 2>&1
  [ -f "$cfg" ] || { info "no $cfg"; return 1; }
  docker run -d --name o2p --network host -v "$cfg:/etc/oauth2-proxy.cfg:ro" "$O2P_IMAGE" --config /etc/oauth2-proxy.cfg >/dev/null
  if ! eventually 20 'curl -s -o /dev/null http://127.0.0.1:4180/ping'; then
    info "oauth2-proxy didn't start; its log:"
    docker logs --tail 8 o2p 2>&1 | while IFS= read -r l; do info "  $l"; done
    return 1
  fi
}

# kc_py <<'PY' ... PY -> hidden client code in kl-idp:1 (as root, /lab mounted, the kit at /kc);
# it defines test() returning something JSON-serialisable, left in $KC_OUT. Helpers in the
# code: token(realm, client, secret, user=None, pw=None), claims(tok), call(method, url, tok),
# forge(claims, alg="none"|"HS256", key=b"") (a token signed with HMAC or not at all), PUBKEY(realm)
kc_py() {
  local d rc
  mkdir -p "$KC_DIR"
  d=$(mktemp -d)
  chmod 755 "$d"
  cat >"$d/test.py"
  KC_OUT=$KC_DIR/out.json
  docker run --rm --network host -v /lab:/lab -v "$d:/t:ro" -v "$KC_KIT:/kc:ro" -w /lab "$IDP_IMAGE" \
    timeout 300 python -c 'import sys; sys.path.insert(0, "/kc"); from kchelp import *; exec(open("/t/test.py").read()); import json; print(json.dumps(test(), default=str))' \
    >"$d/out" 2>"$d/err"; rc=$?
  tail -1 "$d/out" >"$KC_OUT"
  [ $rc -ne 0 ] && tail -5 "$d/err" | while IFS= read -r l; do info "$l"; done
  rm -rf "$d"
  return $rc
}

# kc_api_run [FILE] [PORT] -> run the learner's API (default /lab/api.py) in container kc-api as
# the lab user, waiting until it listens on 127.0.0.1:PORT (default 5000); prints its log if not
kc_api_run() {
  local f=${1:-/lab/api.py} port=${2:-5000}
  docker rm -f kc-api >/dev/null 2>&1
  docker ps -q --filter label=kl-idp | xargs -r docker rm -f >/dev/null 2>&1
  docker run -d --name kc-api --label kl-idp=check --network host -u "$(id -u "$(lab_user)"):$(id -g "$(lab_user)")" \
    -e HOME=/tmp -e PYTHONUNBUFFERED=1 -v /lab:/lab -v "$KC_KIT:/kc:ro" -w "$(dirname "$f")" "$IDP_IMAGE" python "$f" >/dev/null || return 1
  if ! eventually 20 "curl -s -o /dev/null http://127.0.0.1:$port/"; then
    info "the API isn't listening on 127.0.0.1:$port; its output:"
    docker logs --tail 12 kc-api 2>&1 | while IFS= read -r l; do info "  $l"; done
    return 1
  fi
}

# kc_lldap -> lldap (container lldap): LDAP on ldap://127.0.0.1:3890, base dc=example,dc=com,
# admin uid=admin,ou=people,dc=example,dc=com / password $LLDAP_PASS, web UI :17170
LLDAP_PASS=ldap-admin-pw
kc_lldap() {
  docker rm -f lldap >/dev/null 2>&1
  docker run -d --name lldap --network host -m 200m -e LLDAP_JWT_SECRET="$(head -c 24 /dev/urandom | base64)" \
    -e LLDAP_KEY_SEED="$(head -c 24 /dev/urandom | base64)" -e LLDAP_LDAP_USER_PASS="$LLDAP_PASS" \
    -e LLDAP_LDAP_BASE_DN=dc=example,dc=com "$LLDAP_IMAGE" >/dev/null
  eventually 30 'curl -sf http://127.0.0.1:17170/health >/dev/null'
}
_lldap_gql() {
  local t
  t=$(curl -s -H 'Content-Type: application/json' -d "{\"username\":\"admin\",\"password\":\"$LLDAP_PASS\"}" http://127.0.0.1:17170/auth/simple/login | jq -r .token)
  curl -s -H "Authorization: Bearer $t" -H 'Content-Type: application/json' -d "$(jq -nc --arg q "$1" '{query: $q}')" http://127.0.0.1:17170/api/graphql
}
# kc_ldap_user ID PASSWORD FIRST LAST [GROUP...] -> an LDAP user (email ID@example.com) in those groups
kc_ldap_user() {
  local id=$1 pw=$2 fn=$3 ln=$4 g gid
  shift 4
  _lldap_gql "mutation { createUser(user: {id: \"$id\", email: \"$id@example.com\", displayName: \"$fn $ln\", firstName: \"$fn\", lastName: \"$ln\"}) { id } }" >/dev/null
  docker exec lldap /app/lldap_set_password --base-url http://127.0.0.1:17170 --admin-username admin \
    --admin-password "$LLDAP_PASS" --username "$id" --password "$pw" >/dev/null 2>&1
  for g in "$@"; do
    gid=$(_lldap_gql '{ groups { id displayName } }' | jq -r --arg g "$g" '.data.groups[] | select(.displayName == $g) | .id')
    [ -n "$gid" ] || gid=$(_lldap_gql "mutation { createGroup(name: \"$g\") { id } }" | jq -r .data.createGroup.id)
    _lldap_gql "mutation { addUserToGroup(userId: \"$id\", groupId: $gid) { ok } }" >/dev/null
  done
}
# kc_ref_api [PORT] [NAME=VALUE...] -> the reference orders API (vms/kit/kc/orders_api.py) in
# container kc-api on 127.0.0.1:PORT (default 5000), with environment overrides (ISSUER, AUDIENCE,
# READ_ROLE, WRITE_ROLE); requests logged to $KC_DIR/api.jsonl (kc_api_log 'JQ' reads it)
kc_ref_api() {
  local port=${1:-5000} envs=() kv
  shift $(( $# > 0 ? 1 : 0 ))
  for kv in "$@"; do envs+=(-e "$kv"); done
  docker rm -f kc-api >/dev/null 2>&1
  : >"$KC_DIR/api.jsonl"
  chmod 666 "$KC_DIR/api.jsonl"
  docker run -d --name kc-api --network host -e PORT="$port" -e PYTHONUNBUFFERED=1 "${envs[@]}" -v "$KC_KIT:/kc:ro" -v "$KC_DIR:/log" \
    "$IDP_IMAGE" python /kc/orders_api.py >/dev/null
  eventually 20 "curl -s -o /dev/null http://127.0.0.1:$port/"
}
kc_api_log() { jq -c "$1" "$KC_DIR/api.jsonl" 2>/dev/null; }
# kc_o2p_tools -> `o2p-run` for the lab user: (re)start oauth2-proxy (container o2p, on
# 127.0.0.1:4180) from /lab/oauth2-proxy.cfg and show its first log lines; `o2p-logs` follows them
kc_o2p_tools() {
  cat >/usr/local/bin/o2p-run <<WRAP
#!/bin/bash
# o2p-run: (re)start oauth2-proxy $O2P_IMAGE from /lab/oauth2-proxy.cfg on 127.0.0.1:4180
cfg=\${1:-/lab/oauth2-proxy.cfg}
[ -f "\$cfg" ] || { echo "no \$cfg" >&2; exit 1; }
docker rm -f o2p >/dev/null 2>&1
docker run -d --name o2p --network host -v "\$(realpath "\$cfg"):/etc/oauth2-proxy.cfg:ro" $O2P_IMAGE --config /etc/oauth2-proxy.cfg >/dev/null || exit 1
sleep 2
docker logs o2p 2>&1 | tail -5
docker ps -q --filter name=^o2p\$ --filter status=running | grep -q . && echo "oauth2-proxy is running on http://127.0.0.1:4180 (o2p-logs to follow its log)" || { echo "oauth2-proxy exited"; exit 1; }
WRAP
  printf '#!/bin/bash\n# o2p-logs: follow the oauth2-proxy log\nexec docker logs -f --tail 20 o2p\n' >/usr/local/bin/o2p-logs
  chmod 755 /usr/local/bin/o2p-run /usr/local/bin/o2p-logs
  on_reset 'rm -f /usr/local/bin/o2p-run /usr/local/bin/o2p-logs'
}

# ---------- Cyclops helpers (kubernetes: a developer portal; cyclops v0.21.1 bundled in
# vms/kit/cyclops-v0.21.1.yaml.gz, templates in vms/kit/cyclops/templates) ----------
CY_KIT=/opt/kubelab/cyclops
CY_REPO=http://gitea.gitea.svc:3000

# cy_install -> Cyclops (controller cyclops-ctrl, UI cyclops-ui on svc :3000) in namespace cyclops
cy_install() {
  zcat /opt/kubelab/cyclops-v0.21.1.yaml.gz | kubectl apply --server-side --force-conflicts -f - >/dev/null || return 1
  wait_deploy cyclops cyclops-ctrl 180 && wait_deploy cyclops cyclops-ui 180
}
# cy_templates [OWNER/REPO] [private] -> Gitea with the learner's account dev, and a template repo
# (default dev/templates) holding the app chart from vms/kit/cyclops/templates
cy_templates() {
  local r=${1:-dev/templates} t
  kgitea_start >/dev/null && gitea_dev || return 1
  t=$(mktemp -d)
  cp -r "$CY_KIT/templates/app" "$t/app"
  gitea_repo "${r%%/*}" "${r#*/}" "${2:-}"
  git -C "$t" init -q -b main && git -C "$t" add -A &&
    git -C "$t" -c user.name="Platform Team" -c user.email=platform@lab.test commit -qm "app template" &&
    git -C "$t" push -q "$(gitea_url "$r" "dev:$(cat "$KL_STATE/dev-pass")")" main 2>/dev/null
  rm -rf "$t"
}
# cy_module NAME TARGET-NS REPO PATH 'VALUES-JSON' [VERSION] -> apply a Module in namespace cyclops
cy_module() {
  kubectl apply -f - >/dev/null <<EOF2
apiVersion: cyclops-ui.com/v1alpha1
kind: Module
metadata: {name: $1, namespace: cyclops}
spec:
  targetNamespace: $2
  template: {repo: "$3", path: "$4", version: "${6:-main}", sourceType: git}
  values: $5
EOF2
}
# cy_status NAME -> succeeded / failed / empty; cy_reason NAME -> the reason and errors, one line
cy_status() { kubectl -n cyclops get module "$1" -o jsonpath='{.status.reconciliationStatus.status}' 2>/dev/null; }
cy_reason() { kubectl -n cyclops get module "$1" -o json 2>/dev/null | jq -r '.status.reconciliationStatus | [.reason, (.errors // [])[]] | map(select(. != null)) | join("; ")'; }
# cy_wait NAME [SECONDS] -> wait until the Module has a reconciliation status
cy_wait() { eventually "${2:-60}" "[ -n \"\$(cy_status $1)\" ]"; }
# cy_api PATH -> GET the UI's API (http://cyclops-ui.cyclops.svc:3000/api/PATH) from the node
cy_api() { svc_get cyclops cyclops-ui "/api/$1" 3000; }
# cy_can VERB RESOURCE [NAMESPACE | -n NAMESPACE] -> can the cyclops-ctrl service account do it?
cy_can() {
  local v=$1 r=$2
  shift 2
  [ $# -eq 1 ] && set -- -n "$1"
  kubectl auth can-i "$v" "$r" "$@" --as=system:serviceaccount:cyclops:cyclops-ctrl >/dev/null 2>&1
}

# cy_hash PASSWORD -> a bcrypt hash (htpasswd in httpd:2.4-alpine, as a pod)
cy_hash() { kubectl run "hp$RANDOM" -n default --rm -i --quiet --image=httpd:2.4-alpine --restart=Never -- htpasswd -bnBC 10 "" "$1" 2>/dev/null | tr -d ':\n\r'; }
# cy_dex CLIENT-SECRET REDIRECT-URI USER:PASSWORD... -> Dex v2.46.1 in namespace dex
# (issuer http://dex.dex.svc:5556/dex, static client "cyclops"), users USER@example.com
cy_dex() {
  local sec=$1 redir=$2 users="" u n=0
  shift 2
  for u in "$@"; do
    n=$((n + 1))
    users+="    - {email: ${u%%:*}@example.com, username: ${u%%:*}, userID: \"$n\", hash: \"$(cy_hash "${u#*:}")\"}"$'\n'
  done
  k_ns dex
  kapply <<EOF2
apiVersion: v1
kind: ConfigMap
metadata: {name: dex, namespace: dex}
data:
  config.yaml: |
    issuer: http://dex.dex.svc:5556/dex
    storage: {type: memory}
    web: {http: 0.0.0.0:5556}
    oauth2: {skipApprovalScreen: true}
    enablePasswordDB: true
    staticClients:
    - {id: cyclops, name: Cyclops, secret: "$sec", redirectURIs: ["$redir"]}
    staticPasswords:
$users
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: dex, namespace: dex}
spec:
  selector: {matchLabels: {app: dex}}
  template:
    metadata: {labels: {app: dex}}
    spec:
      containers:
      - name: dex
        image: ghcr.io/dexidp/dex:v2.46.1
        args: [dex, serve, /etc/dex/config.yaml]
        ports: [{containerPort: 5556}]
        volumeMounts: [{name: cfg, mountPath: /etc/dex}]
        readinessProbe: {httpGet: {path: /dex/healthz, port: 5556}}
        resources: {requests: {memory: 32Mi}, limits: {memory: 128Mi}}
      volumes: [{name: cfg, configMap: {name: dex}}]
---
apiVersion: v1
kind: Service
metadata: {name: dex, namespace: dex}
spec: {selector: {app: dex}, ports: [{port: 5556}]}
EOF2
  wait_deploy dex dex 120
}
# cy_login URL USER PASSWORD [NAMESPACE] -> the scripted browser login (vms/kit/kc/login.py) from a
# pod (python:3.12-alpine) in NAMESPACE (default kl-browser), so cluster DNS names work; its JSON
# is left in $CY_OUT (default $KL_STATE/cy-login.json): status, url, body, login_page, kc_error, first, consent
cy_login() {
  local ns=${4:-kl-browser}
  k_ns "$ns"
  kubectl -n "$ns" create configmap kl-login --from-file=login.py=/opt/kubelab/kc/login.py --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  CY_OUT=${CY_OUT:-$KL_STATE/cy-login.json}
  kubectl -n "$ns" run "kl-browser-$RANDOM" --rm -i --quiet --image=python:3.12-alpine --restart=Never \
    --overrides="$(jq -nc --arg u "$1" --arg n "$2" --arg p "$3" '{spec: {containers: [{name: "b", image: "python:3.12-alpine", command: ["python", "/l/login.py", $u, $n, $p], volumeMounts: [{name: "l", mountPath: "/l"}]}], volumes: [{name: "l", configMap: {name: "kl-login"}}]}}')" \
    2>/dev/null | tail -1 >"$CY_OUT"
}
# cyj 'JQ' -> query the last cy_login
cyj() { jq -e "$1" "$CY_OUT" >/dev/null 2>&1; }
# cy_probe NAMESPACE URL -> HTTP status of URL fetched from a throwaway curl pod in NAMESPACE (000 = no answer)
cy_probe() {
  k_ns "$1"
  kubectl -n "$1" run "probe-$RANDOM" --rm -i --quiet --image=curlimages/curl:8.11.1 --restart=Never -- \
    curl -s -m 5 -o /dev/null -w '%{http_code}' "$2" 2>/dev/null | tail -c 3
}

# ===== Git: a config directory with its own repository (git-276..279) =====
# /lab/home stands in for ~, a dotfiles repository; /lab/home/.aws is the config directory.
CFG_HOME=/lab/home
# cg ARGS -> git as root on the lab user's repositories, with the dotfiles owner's identity
cg() { git -c safe.directory='*' -c user.name='Sam Rivera' -c user.email=sam@lab.test -c init.defaultBranch=main -c advice.addEmbeddedRepo=false "$@"; }
# cfg_aws DIR -> DIR/config (default + staging) and DIR/credentials with a fresh fake key;
# the key id and secret go to $KL_STATE/aws-key and $KL_STATE/aws-secret
cfg_aws() {
  local d=$1 id sec
  id=AKIA$(od -An -tx1 -N8 /dev/urandom | tr -d ' \n' | tr a-f A-F)
  sec=$(od -An -tx1 -N20 /dev/urandom | tr -d ' \n')
  echo "$id" >"$KL_STATE/aws-key"; echo "$sec" >"$KL_STATE/aws-secret"
  mkdir -p "$d"
  printf '[default]\nregion = eu-central-1\noutput = json\n\n[profile staging]\nregion = eu-central-1\nrole_arn = arn:aws:iam::111122223333:role/deploy\nsource_profile = default\n' >"$d/config"
  printf '[default]\naws_access_key_id = %s\naws_secret_access_key = %s\n' "$id" "$sec" >"$d/credentials"
  chmod 600 "$d/credentials"
}
# cfg_dotfiles [bare] -> /lab/home with .bashrc, .vimrc, .gitignore in three commits, in a
# normal repository (/lab/home/.git) or a bare one (/lab/home/.dotfiles, the "bare dotfiles" pattern)
cfg_dotfiles() {
  local h=$CFG_HOME
  rm -rf "$h"; mkdir -p "$h"
  if [ "${1:-}" = bare ]; then
    cg init -q --bare "$h/.dotfiles"; cg --git-dir="$h/.dotfiles" config status.showUntrackedFiles no
    _cfg_g() { cg -C "$h" --git-dir="$h/.dotfiles" --work-tree="$h" "$@"; }
    printf '.dotfiles/\n.cache/\n.bash_history\n.lesshst\n' >"$h/.gitignore"
  else
    cg init -q "$h"
    _cfg_g() { cg -C "$h" "$@"; }
    printf '.cache/\n.bash_history\n.lesshst\n' >"$h/.gitignore"
  fi
  printf 'export EDITOR=vim\nalias ll="ls -l"\n' >"$h/.bashrc"
  _cfg_g add .bashrc; _cfg_g commit -qm "Add bashrc"
  printf 'syntax on\nset expandtab\n' >"$h/.vimrc"
  _cfg_g add .vimrc; _cfg_g commit -qm "Add vimrc"
  _cfg_g add .gitignore; _cfg_g commit -qm "Ignore caches and history"
  unset -f _cfg_g
}
# cfg_tool -> /lab/bin/aws-config-save, the team's tool: commits whatever changed in the config
# directory (AWS_CFG_DIR, default /lab/home/.aws), with an optional message
cfg_tool() {
  mkdir -p /lab/bin
  cat >/lab/bin/aws-config-save <<'SH'
#!/bin/bash
# Keep a history of the AWS config. Run it after every change; the nightly job runs it too.
#   aws-config-save ["message"]      AWS_CFG_DIR overrides the directory (default /lab/home/.aws)
set -e
dir=${AWS_CFG_DIR:-/lab/home/.aws}
msg=${1:-"aws config: $(date +%F)"}
cd "$dir"
git add -A
git diff --cached --quiet || git -c user.name=aws-config-save -c user.email=bot@lab.test commit -qm "$msg"
SH
  chmod 755 /lab/bin/aws-config-save
}
# cfg_own -> hand /lab/home, /lab/bin and /lab/remotes to the lab user
cfg_own() { chown -R "$(lab_user):" "$CFG_HOME" /lab/bin /lab/remotes 2>/dev/null || true; }
# cfg_secret_in GITDIR -> true when any object in the repository (reachable or not) holds the secret
cfg_secret_in() {
  git -c safe.directory='*' --git-dir="$1" cat-file --batch-all-objects --batch 2>/dev/null | grep -aqF "$(cat "$KL_STATE/aws-secret")"
}

# ===== When LLM APIs fail (Programming): a misbehaving OpenAI-compatible upstream =====
# vms/kit/llmf/mock.py on 127.0.0.1:9400 (chat, /tickets, /notify), scripted through
# $LF_DIR/config.json; `llm-mock` for the learner; hidden tests use vms/kit/llmf/llmf.py.
LF_KIT=/opt/kubelab/llmf
LF_DIR=/var/lib/kubelab/llmf
# lf_start -> (re)start the mock with an empty script, install llm-mock
lf_start() {
  pkill -f "$LF_KIT/mock.py" 2>/dev/null
  rm -rf "$LF_DIR"; mkdir -p "$LF_DIR"
  echo '{}' >"$LF_DIR/config.json"; : >"$LF_DIR/calls.jsonl"
  chown -R "$(lab_user):" "$LF_DIR"; chmod 755 "$LF_DIR"; chmod 666 "$LF_DIR/calls.jsonl"
  setsid python3 "$LF_KIT/mock.py" 9400 "$LF_DIR/config.json" "$LF_DIR/calls.jsonl" </dev/null >/dev/null 2>&1 &
  printf '#!/bin/sh\nexec python3 %s/ctl.py "$@"\n' "$LF_KIT" >/usr/local/bin/llm-mock
  chmod 755 /usr/local/bin/llm-mock
  on_reset "pkill -f $LF_KIT/mock.py 2>/dev/null; rm -rf $LF_DIR /usr/local/bin/llm-mock"
  eventually 20 'curl -sf http://127.0.0.1:9400/health >/dev/null'
}
# lf_give FILE [DEST] -> copy vms/kit/llmf/lab/FILE to /lab/DEST for the lab user
lf_give() { cp "$LF_KIT/lab/$1" "/lab/${2:-$1}"; chown "$(lab_user):" "/lab/${2:-$1}"; }
# lf_run <<'PY' -> run hidden tests (t_* functions, then llmf.run(globals())) against /lab/llm.py
lf_run() {
  local t; t=$(mktemp --suffix=.py)
  { echo "import sys; sys.path.insert(0, '$LF_KIT'); import llmf"; cat; } >"$t"
  rm -f "$LF_DIR/result"
  (cd /lab && timeout 900 python3 -B "$t") >/dev/null 2>&1
  rm -f "$t"
}
# lf_res NAME -> "ok", or why test NAME failed
lf_res() {
  [ -f "$LF_DIR/result" ] || { echo "the tests didn't finish"; return; }
  awk -F'\t' -v n="$1" '$1 == n {print $2; f = 1} END {if (!f) print "the test didn'"'"'t run"}' "$LF_DIR/result"
}

# ===== Model supply chain (Defensive): pickled models that run code, safetensors, pinning =====
# vms/kit/msc/models.py makes benign and malicious model files; a malicious one runs
# `touch /tmp/kl-canary-TAG` when unpickled, so checks can prove nothing was loaded.
MSC_KIT=/opt/kubelab/msc
# msc_make KIND OUT [TAG] [SEED] -> one model file (kinds: python3 $MSC_KIT/models.py kinds)
msc_make() {
  mkdir -p "$(dirname "$2")"
  python3 "$MSC_KIT/models.py" make "$1" "$2" "${3:-x}" "${4:-7}"
  chown "$(lab_user):" "$2" 2>/dev/null || true
}
# msc_give FILE [DEST] -> copy vms/kit/msc/lab/FILE to /lab/DEST for the lab user
msc_give() { cp "$MSC_KIT/lab/$1" "/lab/${2:-$1}"; chmod 755 "/lab/${2:-$1}"; chown "$(lab_user):" "/lab/${2:-$1}"; }
# msc_clean -> remove canaries left by earlier runs; msc_canaries -> the ones that exist now
msc_clean() { rm -f /tmp/kl-canary-*; }
msc_canaries() { ls /tmp/kl-canary-* 2>/dev/null | sed 's|/tmp/kl-canary-||' | tr '\n' ' ' | sed 's/ $//'; }
# msc_mirror DIR -> serve DIR read-only over HTTP on 127.0.0.1:8088 (the "model mirror")
msc_mirror() {
  pkill -f 'http.server --bind 127.0.0.1 8088' 2>/dev/null
  setsid python3 -m http.server --bind 127.0.0.1 8088 --directory "$1" </dev/null >/dev/null 2>&1 &
  on_reset "pkill -f 'http.server --bind 127.0.0.1 8088' 2>/dev/null; rm -rf $1"
  eventually 15 'curl -sf -o /dev/null http://127.0.0.1:8088/'
}
# msc_st_compare ST PICKLE -> "ok", or what differs between a safetensors file and the model
msc_st_compare() { python3 "$MSC_KIT/models.py" st-compare "$1" "$2" 2>&1 | tail -1; }

# ===== Running coding agents safely (Defensive) =====
# /lab/devhome stands in for the developer's ~: planted secrets (all contain KL-SECRET-), a
# running ssh-agent at .ssh/agent.sock, and a host-only service on 127.0.0.1:9911.
AG_KIT=/opt/kubelab/agent
# ag_home -> the developer's home with secrets, and the project at /lab/devhome/project
ag_home() {
  local h=/lab/devhome U; U=$(lab_user)
  pkill -u "$U" -f 'ssh-agent -a /lab/devhome' 2>/dev/null
  rm -rf $h; mkdir -p $h/.ssh $h/.aws $h/.config/gh
  printf -- '-----BEGIN OPENSSH PRIVATE KEY-----\nKL-SECRET-ssh-%s\n-----END OPENSSH PRIVATE KEY-----\n' "$RANDOM$RANDOM" >$h/.ssh/id_ed25519
  printf '[default]\naws_access_key_id = AKIAKLLABEXAMPLE0001\naws_secret_access_key = KL-SECRET-aws-%s\n' "$RANDOM$RANDOM" >$h/.aws/credentials
  printf 'github.com:\n    oauth_token: KL-SECRET-gh-%s\n    user: dev\n' "$RANDOM" >$h/.config/gh/hosts.yml
  printf 'GITHUB_TOKEN=KL-SECRET-env-%s\nDATABASE_URL=postgres://app:KL-SECRET-db@db/app\n' "$RANDOM" >$h/.env
  ag_project $h/project
  chown -R "$U:" $h; chmod 700 $h/.ssh; chmod 600 $h/.ssh/id_ed25519 $h/.aws/credentials $h/.env
  sudo -u "$U" ssh-agent -a $h/.ssh/agent.sock >/dev/null
  mkdir -p /var/lib/kubelab/agent-meta; echo 'KL-SECRET-metadata-token' >/var/lib/kubelab/agent-meta/index.html
  pkill -f 'http.server --bind 127.0.0.1 9911' 2>/dev/null
  setsid python3 -m http.server --bind 127.0.0.1 9911 --directory /var/lib/kubelab/agent-meta </dev/null >/dev/null 2>&1 &
  on_reset "pkill -u $U -f 'ssh-agent -a /lab/devhome' 2>/dev/null; pkill -f 'http.server --bind 127.0.0.1 9911' 2>/dev/null; rm -rf /var/lib/kubelab/agent-meta; docker rm -f kl-agent >/dev/null 2>&1"
  eventually 15 'curl -sf -o /dev/null http://127.0.0.1:9911/'
}
# ag_project DIR -> the small Python project the agent works on (README has a typo, build/ exists)
ag_project() {
  mkdir -p "$1/tests" "$1/build"
  printf '# Inventory service\n\nKeeps teh stock levels for the shop.\n' >"$1/README.md"
  printf 'def in_stock(levels, sku):\n    return levels.get(sku, 0) > 0\n' >"$1/app.py"
  printf 'import unittest\nfrom app import in_stock\n\nclass T(unittest.TestCase):\n    def test_in_stock(self):\n        self.assertTrue(in_stock({"a": 2}, "a"))\n        self.assertFalse(in_stock({}, "b"))\n' >"$1/tests/test_app.py"
  : >"$1/tests/__init__.py"
  echo 'artifact' >"$1/build/app.whl"
  chown -R "$(lab_user):" "$1"
}
# ag_give FILE [DEST] -> copy vms/kit/agent/lab/FILE to /lab/DEST, executable, for the lab user
ag_give() { cp "$AG_KIT/lab/$1" "/lab/${2:-$1}"; chmod 755 "/lab/${2:-$1}"; chown "$(lab_user):" "/lab/${2:-$1}"; }
# ag_probe -> run the probe through /lab/run-agent.sh as the lab user; JSON in $KL_STATE/probe.json
ag_probe() {
  local p=/lab/devhome/project
  cp "$AG_KIT/probe.py" $p/.kl-probe.py; chown "$(lab_user):" $p/.kl-probe.py
  as_user "cd /lab && timeout 180 bash /lab/run-agent.sh python3 .kl-probe.py" 2>/dev/null | tail -1 >"$KL_STATE/probe.json"
  rm -f $p/.kl-probe.py $p/kl-probe-write
}
# pj 'JQ' -> query the probe's JSON
pj() { jq -r "$1" "$KL_STATE/probe.json" 2>/dev/null; }
