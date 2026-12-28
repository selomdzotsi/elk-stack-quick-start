#!/usr/bin/env bash
# Installs a single-server ELK 8.x stack (Elasticsearch, Kibana, Logstash, Filebeat)
# on Ubuntu, and enables UFW allowing only SSH and Kibana on the interface you choose.
# Usage: sudo bash install-elk.sh      Safe to re-run. Log: /var/log/elk-install.log
set -Eeuo pipefail
umask 022

LOG=/var/log/elk-install.log
BACKUP=/root/elk-backup-$(date +%Y%m%d-%H%M%S)
ES_BIN=/usr/share/elasticsearch/bin
ES_YML=/etc/elasticsearch/elasticsearch.yml
KB_YML=/etc/kibana/kibana.yml
CA=/etc/elasticsearch/certs/http_ca.crt
ES=https://localhost:9200
TMP_USER=elk_setup_tmp
STEP=startup TMP='' USER_ADDED=0

say()  { STEP=$*; printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
run()  { "$@" >>"$LOG" 2>&1; }
ask()  { local a; read -rp "$1 [y/N] " a; [[ $a =~ ^[Yy] ]]; }
api()  { curl -K "$TMP/curlrc" "$@"; }
wait_for() { # wait_for SECONDS COMMAND...
  local end=$((SECONDS + $1)); shift
  until "$@" >/dev/null 2>&1; do ((SECONDS < end)) || return 1; sleep 2; done
}
backup() { if [[ -f $1 ]]; then install -d -m 700 "$BACKUP"; cp -p "$1" "$BACKUP/"; fi; }
set_yml() { sed -i "/^${2//./\\.}:/d" "$1"; printf '\n%s: %s\n' "$2" "$3" >>"$1"; }

on_err() {
  trap - ERR
  printf '\033[1;31mFAILED during "%s" (line %s). Last log lines:\033[0m\n' "$STEP" "$1" >&2
  tail -n 15 "$LOG" 2>/dev/null | grep -vi password >&2 || true
  echo "Full log: $LOG. Once the cause is fixed, it is safe to re-run." >&2
}
cleanup() {
  if ((USER_ADDED)); then
    "$ES_BIN/elasticsearch-users" userdel "$TMP_USER" >/dev/null 2>&1 ||
      warn "Remove the temporary admin yourself: $ES_BIN/elasticsearch-users userdel $TMP_USER"
  fi
  if [[ -n $TMP ]]; then rm -rf "$TMP"; fi
}
trap 'on_err $LINENO' ERR
trap cleanup EXIT

# ---------------------------------------------------------------- pre-checks
say "Checking the system"
((EUID == 0)) || die "Run with sudo."
# shellcheck source=/dev/null
. /etc/os-release
[[ $ID == ubuntu ]] || die "This script supports Ubuntu only (found $ID)."
[[ -d /run/systemd/system ]] || die "systemd is required."
[[ $(dpkg --print-architecture) =~ ^(amd64|arm64)$ ]] || die "Only amd64 and arm64 are supported."
install -m 600 /dev/null "$LOG"

RAM=$(awk '/^MemTotal/{print int($2/1024)}' /proc/meminfo)
DISK=$(df -Pm /var | awk 'NR==2{print int($4/1024)}')
((RAM >= 3500)) || die "At least 4 GB of RAM is needed (found ${RAM} MB)."
((RAM >= 7500)) || warn "Only ${RAM} MB of RAM; 8 GB or more is recommended."
((DISK >= 10)) || die "At least 10 GB free is needed on /var (found ${DISK} GB)."

for p in 9200:elasticsearch 9300:elasticsearch 5601:kibana 5044:logstash 9600:logstash; do
  if [[ $(systemctl show "${p#*:}" -p MainPID --value) =~ ^0?$ && -n $(ss -Hltn "sport = :${p%:*}") ]]; then
    die "Port ${p%:*} is already used by something other than ${p#*:}."
  fi
done
if grep -qsE '^(discovery\.seed_hosts|xpack\.security\.enabled: *false)' "$ES_YML"; then
  die "$ES_YML belongs to a multi-node or unsecured install; this script won't change it."
fi
FRESH=1; if dpkg -s elasticsearch 2>/dev/null | grep -q '^Status:.* installed$'; then FRESH=0; fi

# ---------------------------------------------------------------- questions
say "Choosing the network interface"
mapfile -t IFS_LIST < <(ip -4 -o addr show scope global | awk '{split($4,a,"/"); print $2, a[1]}')
((${#IFS_LIST[@]})) || die "No interface with an IPv4 address was found."
for i in "${!IFS_LIST[@]}"; do echo "  $((i + 1))) ${IFS_LIST[i]}"; done
while :; do
  read -rp "Interface for Kibana and SSH access [1-${#IFS_LIST[@]}]: " n
  if [[ $n =~ ^[1-9][0-9]?$ ]] && ((n <= ${#IFS_LIST[@]})); then break; fi
  echo "Enter a number from the list."
done
read -r IFACE IP <<<"${IFS_LIST[n - 1]}"

if [[ ! $IP =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.) ]]; then
  warn "$IP is a public address. Kibana uses plain HTTP, so logins could be intercepted."
fi
if ip -4 -o addr show dev "$IFACE" | grep -q dynamic; then
  warn "$IP comes from DHCP. If it changes, update server.host in $KB_YML."
fi

# SSH ports come from sshd's config and, on newer Ubuntu, ssh.socket.
install -d -m 755 /run/sshd
SSH_PORTS=$({ sshd -T 2>/dev/null | awk '$1=="port"{print $2}'
  if systemctl is-active -q ssh.socket; then
    systemctl show ssh.socket -p Listen --value | grep -oP ':\K\d+(?= \(Stream)'
  fi; } | sort -un || true)
SSH_PORTS=${SSH_PORTS:-22}

# Also allow SSH on any interface in use by a current session, to avoid a lockout.
SSH_IFACES=$IFACE
for p in $SSH_PORTS; do
  while read -r addr; do
    dev=$(ip -o addr | awk -v a="$addr" '{split($4,x,"/"); if (x[1]==a) {print $2; exit}}')
    if [[ -n $dev && $dev != lo && " $SSH_IFACES " != *" $dev "* ]]; then SSH_IFACES+=" $dev"; fi
  done < <(ss -Htn state established "sport = :$p" |
    awk '{print $3}' | sed -E 's/:[0-9]+$//; s/[][]//g; s/^::ffff://; s/%.*//' | sort -u)
done
if [[ $SSH_IFACES != "$IFACE" ]]; then
  warn "SSH will also stay open on:${SSH_IFACES#"$IFACE"} (in use by a current session)."
fi

RESET_UFW=0
if command -v ufw >/dev/null; then
  OLD_RULES=$(ufw show added | grep '^ufw ' | grep -v elk-install || true)
  if [[ -n $OLD_RULES ]]; then
    warn "UFW already has other rules:"; echo "$OLD_RULES"
    if ask "Remove them, so only SSH and Kibana are allowed?"; then RESET_UFW=1; fi
  fi
fi
if command -v docker >/dev/null; then warn "Ports published by Docker bypass UFW."; fi

echo
echo "Listening now (everything except SSH and Kibana will be blocked from outside,"
echo "unless you kept a UFW rule for it):"
ss -Hltun | awk '$5 !~ /^(127\.|\[::1\])/ {print "  " $1, $5}' | sort -u
cat <<EOF

Plan:
  - Install or upgrade the four Elastic 8.x packages
  - Kibana at http://$IP:5601; Elasticsearch and Logstash on localhost only
  - Replace logstash.conf and filebeat.yml (existing files are backed up)
  - Enable UFW: allow SSH ($(xargs <<<"$SSH_PORTS")) on $SSH_IFACES, and 5601 on $IFACE
EOF
ask "Continue?" || { echo "Cancelled. No changes were made."; exit 0; }

# ---------------------------------------------------------------- packages
export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l
APT=(apt-get -y -q -o DPkg::Lock::Timeout=300 -o Acquire::Retries=3
  -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold)

say "Adding the Elastic repository"
run "${APT[@]}" update
run "${APT[@]}" install curl gpg ca-certificates openssl ufw rsyslog
REPOS=$(grep -rhsoE '^[^#]*artifacts\.elastic\.co/packages/[^/ ]+' /etc/apt/sources.list /etc/apt/sources.list.d/ || true)
if [[ -z $REPOS ]]; then
  KEY=/usr/share/keyrings/elasticsearch-keyring.gpg
  curl -fsSL --retry 3 https://artifacts.elastic.co/GPG-KEY-elasticsearch | gpg --dearmor --yes -o "$KEY"
  chmod 644 "$KEY"
  echo "deb [signed-by=$KEY] https://artifacts.elastic.co/packages/8.x/apt stable main" \
    >/etc/apt/sources.list.d/elastic-8.x.list
  run "${APT[@]}" update
elif grep -qv '/8\.x$' <<<"$REPOS"; then
  die "A different Elastic repository is configured: $REPOS"
else
  echo "Already in place."
fi

say "Installing the packages (this can take several minutes)"
run "${APT[@]}" install elasticsearch kibana logstash filebeat
# shellcheck disable=SC2016
VERSIONS=$(dpkg-query -W -f '${Version}\n' elasticsearch kibana logstash filebeat | sed -E 's/^1://; s/-1$//' | sort -u)
(($(wc -l <<<"$VERSIONS") == 1)) || die "Package versions differ: $(xargs <<<"$VERSIONS")"
[[ -f $CA ]] || die "$CA is missing; Elasticsearch's automatic security setup did not run."

# ---------------------------------------------------------------- firewall
say "Configuring UFW"
if ((RESET_UFW)); then run ufw --force reset; fi
run ufw default deny incoming
run ufw default allow outgoing
for p in $SSH_PORTS; do
  for dev in $SSH_IFACES; do
    run ufw allow in on "$dev" to any port "$p" proto tcp comment 'elk-install ssh'
  done
done
run ufw allow in on "$IFACE" to any port 5601 proto tcp comment 'elk-install kibana'
RULES=$(ufw show added)
for p in $SSH_PORTS; do
  grep -q "on $IFACE to any port $p " <<<"$RULES" || die "SSH rule missing; UFW was not enabled."
done
run ufw --force enable

# ---------------------------------------------------------------- elasticsearch
say "Configuring Elasticsearch"
# On a re-run, stop the senders first. Logstash can't shut down cleanly once its
# Elasticsearch password has changed, and its service has no stop timeout.
for s in filebeat logstash; do
  run timeout 60 systemctl stop "$s" || run systemctl kill -s KILL "$s" || true
done
backup "$ES_YML"
sed -i '/^cluster\.initial_master_nodes:/d' "$ES_YML"
set_yml "$ES_YML" network.host 127.0.0.1
set_yml "$ES_YML" http.host 127.0.0.1
set_yml "$ES_YML" discovery.type single-node
if ! grep -rqs '^-Xmx' /etc/elasticsearch/jvm.options.d/; then
  HEAP=$((RAM / 4 > 31000 ? 31000 : RAM / 4)) # a quarter of RAM, leaving room for the rest
  printf -- '-Xms%sm\n-Xmx%sm\n' "$HEAP" "$HEAP" >/etc/elasticsearch/jvm.options.d/heap.options
fi
run systemctl daemon-reload
run systemctl enable elasticsearch
run systemctl restart elasticsearch

# Short-lived admin used only for setup; removed on exit, even after a failure.
TMP=$(mktemp -d); chmod 711 "$TMP"
TMP_PW=$(openssl rand -hex 24)
"$ES_BIN/elasticsearch-users" userdel "$TMP_USER" >/dev/null 2>&1 || true
USER_ADDED=1
run "$ES_BIN/elasticsearch-users" useradd "$TMP_USER" -p "$TMP_PW" -r superuser
install -m 600 /dev/null "$TMP/curlrc"
printf 'user = "%s:%s"\ncacert = "%s"\nsilent\nshow-error\nfail\nmax-time = 20\n' \
  "$TMP_USER" "$TMP_PW" "$CA" >"$TMP/curlrc"
wait_for 90 api "$ES" || die "Elasticsearch is not answering. See: journalctl -u elasticsearch"

# ---------------------------------------------------------------- kibana
say "Configuring Kibana"
backup "$KB_YML"
if ! grep -q '^elasticsearch\.serviceAccountToken:' "$KB_YML"; then
  TOKEN=$("$ES_BIN/elasticsearch-create-enrollment-token" -s kibana)
  run /usr/share/kibana/bin/kibana-setup --enrollment-token "$TOKEN"
fi
set_yml "$KB_YML" server.host "\"$IP\""
set_yml "$KB_YML" server.publicBaseUrl "\"http://$IP:5601\""
if ! grep -q '^xpack\.encryptedSavedObjects\.encryptionKey:' "$KB_YML"; then
  /usr/share/kibana/bin/kibana-encryption-keys generate -q 2>>"$LOG" | grep '^xpack' >>"$KB_YML"
fi
chown root:kibana "$KB_YML"; chmod 660 "$KB_YML"
find /var/lib/kibana -maxdepth 1 -name 'ca_*.crt' -exec chown kibana:kibana {} +
install -d /etc/systemd/system/kibana.service.d
cat >/etc/systemd/system/kibana.service.d/override.conf <<'EOF'
[Unit]
Wants=network-online.target
After=network-online.target tailscaled.service elasticsearch.service
StartLimitIntervalSec=0
[Service]
Restart=on-failure
RestartSec=10
EOF
run systemctl daemon-reload
run systemctl enable kibana
run systemctl restart kibana

# ---------------------------------------------------------------- logstash
say "Configuring Logstash"
LS_PW=$(openssl rand -hex 24)
install -m 600 /dev/null "$TMP/user.json"
echo "{\"password\":\"$LS_PW\",\"roles\":[\"logstash_writer\"]}" >"$TMP/user.json"
JSON='Content-Type: application/json'
run api -X PUT -H "$JSON" "$ES/_security/role/logstash_writer" -d '{"cluster":["monitor"],
  "indices":[{"names":["filebeat-*"],"privileges":["auto_configure","create_doc","view_index_metadata"]}]}'
run api -X PUT -H "$JSON" "$ES/_security/user/logstash_internal" --data "@$TMP/user.json"

install -o root -g logstash -m 640 "$CA" /etc/logstash/http_ca.crt
KS=(/usr/share/logstash/bin/logstash-keystore --path.settings /etc/logstash)
if [[ ! -f /etc/logstash/logstash.keystore ]]; then echo y | run "${KS[@]}" create; fi
run "${KS[@]}" remove ES_PWD || true
echo "$LS_PW" | run "${KS[@]}" add ES_PWD --stdin
chown root:logstash /etc/logstash/logstash.keystore; chmod 640 /etc/logstash/logstash.keystore

LS_CONF=/etc/logstash/conf.d/logstash.conf
backup "$LS_CONF"
ls_output() { # $1 = optional extra setting
  cat <<EOF
    elasticsearch {
      hosts => ["$ES"]
      ssl_certificate_authorities => ["/etc/logstash/http_ca.crt"]
      user => "logstash_internal"
      password => "\${ES_PWD}"
      index => "%{[@metadata][beat]}-%{[@metadata][version]}"
      action => "create"
      manage_template => false
      ilm_enabled => false
      $1
    }
EOF
}
cat >"$LS_CONF" <<EOF
input { beats { host => "127.0.0.1" port => 5044 } }

filter {
  # A duplicate of message in event.original breaks Filebeat's system.auth parsing.
  if [event][original] and [event][original] == [message] {
    mutate { remove_field => ["[event][original]"] }
  }
}

output {
  if [@metadata][pipeline] {
$(ls_output 'pipeline => "%{[@metadata][pipeline]}"')
  } else {
$(ls_output '')
  }
}
EOF
install -d -o logstash -g logstash "$TMP/logstash"
run runuser -u logstash -- /usr/share/logstash/bin/logstash --path.settings /etc/logstash \
  --path.data "$TMP/logstash" -t
chown -R logstash /var/log/logstash # the keystore tool, run as root, creates log files here
run systemctl enable logstash
run systemctl restart logstash

# ---------------------------------------------------------------- filebeat
say "Configuring Filebeat"
backup /etc/filebeat/filebeat.yml
cat >/etc/filebeat/filebeat.yml <<'EOF'
filebeat.config.modules:
  path: ${path.config}/modules.d/*.yml
setup.template.settings:
  index.number_of_shards: 1
  index.number_of_replicas: 0
processors:
  - add_host_metadata: ~
output.logstash:
  hosts: ["127.0.0.1:5044"]
EOF
chmod 600 /etc/filebeat/filebeat.yml
run filebeat modules enable system
sed -i 's/enabled: false/enabled: true/' /etc/filebeat/modules.d/system.yml
run filebeat test config

kibana_ready() { curl -fsS -m 5 "http://$IP:5601/api/status" | grep -q '"level":"available"'; }
wait_for 240 kibana_ready || die "Kibana did not start. See: journalctl -u kibana"
# shellcheck disable=SC2016
TMP_PW=$TMP_PW run filebeat setup --index-management --pipelines --dashboards --modules system \
  -M system.syslog.enabled=true -M system.auth.enabled=true \
  --path.data "$TMP/filebeat" --path.logs "$TMP/filebeat" \
  -E setup.template.overwrite=true -E output.logstash.enabled=false \
  -E "output.elasticsearch.hosts=[\"$ES\"]" -E "output.elasticsearch.username=$TMP_USER" \
  -E 'output.elasticsearch.password=${TMP_PW}' \
  -E "output.elasticsearch.ssl.certificate_authorities=[\"$CA\"]" \
  -E "setup.kibana.host=http://$IP:5601" -E "setup.kibana.username=$TMP_USER" \
  -E 'setup.kibana.password=${TMP_PW}'
logstash_ready() { [[ -n $(ss -Hltn 'sport = :5044') ]]; }
wait_for 120 logstash_ready || die "Logstash did not start. See: journalctl -u logstash"
run systemctl enable filebeat
run systemctl restart filebeat

# ---------------------------------------------------------------- final checks
say "Running final checks"
FAILS=0
check() { # check DESCRIPTION COMMAND...
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then echo "  [ OK ] $d"; else echo "  [FAIL] $d"; FAILS=$((FAILS + 1)); fi
}
service_ok() { systemctl is-active -q "$1" && systemctl is-enabled -q "$1"; }
cluster_ok() { api "$ES/_cluster/health" | grep -qE '"status":"(green|yellow)"'; }
local_only() { ! ss -Hltn 'sport = :9200 or sport = :9300 or sport = :5044 or sport = :9600' |
  awk '{print $4}' | grep -qvE '^(127\.|\[::1\]|\[::ffff:127\.)'; }
ufw_ok() { local s; s=$(ufw status verbose); grep -q '^Status: active' <<<"$s" && grep -q 'deny (incoming)' <<<"$s"; }
MARK=elktest-$(openssl rand -hex 6)
log_arrived() { # found in Elasticsearch, and parsed without an error
  api -G "$ES/filebeat-*/_count" --data-urlencode "q=message:\"$MARK\" AND NOT _exists_:error.message" |
    grep -q '"count":[1-9]'
}

logger -p auth.info -t sshd "$MARK"
check "Test log went through Filebeat and Logstash into Elasticsearch" wait_for 120 log_arrived
for s in elasticsearch kibana logstash filebeat; do check "$s is running and enabled on boot" service_ok "$s"; done
check "Elasticsearch cluster is healthy" cluster_ok
check "Kibana is available at http://$IP:5601" kibana_ready
check "Elasticsearch and Logstash listen on localhost only" local_only
check "UFW is active and denies other incoming traffic" ufw_ok
echo; ufw status

((FAILS == 0)) || die "$FAILS check(s) failed. See $LOG and: journalctl -u <service>"

say "Finished with no errors"
echo "Kibana:   http://$IP:5601"
echo "Username: elastic"
if ((FRESH)); then
  echo "Password: $("$ES_BIN/elasticsearch-reset-password" -u elastic -b -s)   (save it now; it is not stored)"
else
  echo "Password: unchanged. To reset it: sudo $ES_BIN/elasticsearch-reset-password -u elastic"
fi
if [[ -d $BACKUP ]]; then echo "Backups:  $BACKUP"; fi
