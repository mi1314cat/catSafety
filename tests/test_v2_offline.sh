#!/usr/bin/env bash
# Offline regression tests for catSafety v2 (no real firewall commands are run).
# Requires: bash, python3.  Set CS_TEST_ROOT to a writable directory.
set -u

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAKEBIN="$REPO/tests/fakes"
TEST_ROOT="${CS_TEST_ROOT:-}"
if [[ -z "$TEST_ROOT" ]]; then
    echo "CS_TEST_ROOT must be set to a writable test directory" >&2
    exit 2
fi
mkdir -p "$TEST_ROOT"
export TMPDIR="$TEST_ROOT/tmp"
mkdir -p "$TMPDIR"
# Deliberately exclude /usr/sbin and /sbin so the real firewall commands cannot
# be reached when a fake is temporarily removed.
export PATH="$FAKEBIN:/usr/local/bin:/usr/bin:/bin"

PASS=0
FAIL=0
t_pass() { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$*"; }
t_fail() { FAIL=$((FAIL + 1)); printf '  FAIL: %s\n' "$*"; }
t_check() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then t_pass "$d"; else t_fail "$d"; fi; }
t_check_not() { local d="$1"; shift; if "$@" >/dev/null 2>&1; then t_fail "$d"; else t_pass "$d"; fi; }
t_eq() {
    if [[ "$2" == "$3" ]]; then t_pass "$1"; else t_fail "$1 (got='$2' want='$3')"; fi
}
t_has() {
    if grep -Fq -- "$2" "$3"; then t_pass "$1"; else t_fail "$1 (missing '$2' in $3)"; fi
}
t_no() {
    if grep -Fq -- "$2" "$3"; then t_fail "$1 (unexpected '$2' in $3)"; else t_pass "$1"; fi
}

setup_group() { # <name> <backend> [enabled] [ufw_ipv6]
    local name="$1" backend="$2" enabled="${3:-1}" ufwv6="${4:-yes}"
    GROUP="$TEST_ROOT/$name"
    rm -rf -- "${TEST_ROOT:?}/${name:?}"
    mkdir -p "$GROUP/root" "$GROUP/run" "$GROUP/kernels/xray" "$GROUP/kernels/mihomo" "$GROUP/kernels/sb"
    export FAKE_STATE="$GROUP/state"
    mkdir -p "$FAKE_STATE"
    export CS_ROOT="$GROUP/root"
    export CS_LEDGER="$CS_ROOT/ledger.tsv"
    export CS_STATE="$CS_ROOT/backend"
    export CS_LOG="$GROUP/catSafety.log"
    export CS_BACKUP="$GROUP/backup"
    export CS_RUN_DIR="$GROUP/run"
    export CS_UFW_DEFAULT_FILE="$GROUP/ufw.default"
    export CS_STALE_FILE="$CS_ROOT/stale.tsv"
    export CS_LAST_SCAN_FILE="$CS_ROOT/last-scan"
    export CS_OWNERS_DIR="$CS_ROOT/owners"
    export CS_HOOKS_DIR="$CS_ROOT/hooks"
    export CS_AUTOSCAN_FILE="$CS_ROOT/autoscan"
    export CS_AUTOSCAN_ALLOW_FILE="$CS_ROOT/autoscan.allow"
    export CS_AUTOSCAN_REPORT_FILE="$CS_ROOT/autoscan-report.tsv"
    export CS_AUTOCLOSE_FILE="$CS_ROOT/autoclose"
    export CS_TOKEN_DIR="$CS_ROOT/tokens"
    export CS_LOCK_FILE="$CS_ROOT/.lock"
    export CS_LOCK_TIMEOUT="5"
    export CS_DOCKER_CACHE="$CS_ROOT/docker.tsv"
    export CS_X_DIR="$GROUP/kernels/xray"
    export CS_M_DIR="$GROUP/kernels/mihomo"
    export CS_SB_DIR="$GROUP/kernels/sb"
    export CS_X_LEDGER="$GROUP/kernels/xray.fwports"
    export CS_M_LEDGER="$GROUP/kernels/mihomo.fwports"
    export CS_SB_LEDGER="$GROUP/kernels/sb.fwports"
    export CS_SSH_PORTS_CACHE="22"
    export CS_NEVER_TOUCH="80 443 8443"
    unset CS_BACKEND_CACHE CS_UFW_ALLOW_CACHE CS_AUTOSYNC_THROTTLE 2>/dev/null || true
    printf '%s\n' "$backend" >"$CS_ROOT/backend"
    printf '%s\n' "$enabled" >"$CS_ROOT/enabled"
    printf 'IPV6=%s\n' "$ufwv6" >"$CS_UFW_DEFAULT_FILE"
    printf 'LISTEN 0 128 0.0.0.0:22 0.0.0.0:*\n' >"$FAKE_STATE/ss.tcp"
    : >"$FAKE_STATE/ss.udp"
    : >"$FAKE_STATE/docker.ps"
    : >"$FAKE_STATE/ufw.state"
    # Fake ufw starts inactive with no rules.
    printf '{"active":false,"rules":[]}' >"$FAKE_STATE/ufw.state"
    # shellcheck disable=SC1090
    source "$REPO/catSafety.sh"
}

ufw_activate() { ufw --force enable >/dev/null 2>&1 || true; }
ss_tcp() { printf '%s\n' "$@" >"$FAKE_STATE/ss.tcp"; }
ss_udp() { printf '%s\n' "$@" >"$FAKE_STATE/ss.udp"; }
ledger_count() { [[ -f "$CS_LEDGER" ]] && wc -l <"$CS_LEDGER" || echo 0; }

test_json_ledger_migration_and_plan() {
    echo "== test_json_v1_v2_migration"
    setup_group json nft 0 yes
    printf 'xray\tboth\t18300\tkernel\t1700000000\nlegacy\ttcp\t9443\timported\t1700000001\n' >"$CS_LEDGER"
    local out
    out=$(bash "$REPO/catSafety.sh" json 2>/dev/null)
    if printf '%s' "$out" | python3 -c '
import json,sys
o=json.load(sys.stdin)
assert o["schema"]==2
for k in ("version","backend","enabled","ssh_ports","ledger","owners","guard","fail2ban","autoscan"):
    assert k in o, k
assert o["ledger"]==2 and len(o["ports"])==2
p=o["ports"][0]
assert p["owner"]=="xray" and p["proto"]=="both" and p["port"]==18300
assert p["range"] is None and p["family"]=="both" and p["lease"]==0
assert p["source"]=="kernel" and p["tag"]=="kernel"
assert "docker" in o and "capabilities" in o
assert o["autoscan"] is False and o["autoscan_mode"]=="report"
assert o["capabilities"]["family"]=={"v4":True,"v6":True}
'; then t_pass "json v2 shape and v1 fields"; else t_fail "json v2 shape and v1 fields"; fi

    out=$(bash "$REPO/catSafety.sh" json --v1 2>/dev/null)
    if printf '%s' "$out" | python3 -c '
import json,sys
o=json.load(sys.stdin)
assert "schema" not in o and "ports" not in o
for k in ("version","backend","enabled","ssh_ports","ledger","owners","guard","fail2ban","autoscan"):
    assert k in o, k
assert o["ledger"]==2 and o["autoscan"]==0
'; then t_pass "json v1 compatibility"; else t_fail "json v1 compatibility"; fi

    out=$(bash "$REPO/catSafety.sh" json v2 2>/dev/null)
    if printf '%s' "$out" | python3 -c 'import json,sys; assert json.load(sys.stdin)["schema"]==2'; then
        t_pass "json v2 alias"
    else t_fail "json v2 alias"; fi

    # Migration is idempotent and preserves old rows.
    bash "$REPO/catSafety.sh" ledger migrate >/dev/null 2>&1
    local line
    line=$(sed -n '1p' "$CS_LEDGER")
    IFS=$'\t' read -r o p n tag ts fam lease rng <<<"$line"
    t_eq "migrate keeps first row family" "$fam" "both"
    t_eq "migrate keeps first row lease" "$lease" "0"
    t_eq "migrate keeps first row range empty" "$rng" ""
    t_check "migrate backup created" bash -c "ls '$CS_ROOT'/ledger.tsv.bak.* >/dev/null 2>&1"
    bash "$REPO/catSafety.sh" ledger migrate >/dev/null 2>&1
    t_eq "migrate idempotent row count" "$(ledger_count)" "2"

    # plan/diff/verify never mutate ledger or fake backend state.
    local before_ledger before_ufw before_nft
    before_ledger=$(cat "$CS_LEDGER")
    mkdir -p "$CS_OWNERS_DIR"
    printf 'tcp 24000\nudp 24001-24005 v6\n' >"$CS_OWNERS_DIR/man.ports"
    out=$(bash "$REPO/catSafety.sh" plan --json 2>/dev/null)
    if printf '%s' "$out" | python3 -c '
import json,sys
o=json.load(sys.stdin)
acts=o["actions"]
assert any(a["action"]=="open" and a["owner"]=="man" and a["proto"]=="tcp" and a["port"]==24000 for a in acts)
assert any(a["action"]=="open" and a["owner"]=="man" and a["proto"]=="udp" and a["range"]=="24001-24005" and a["family"]=="v6" for a in acts)
'; then t_pass "plan JSON manifest actions"; else t_fail "plan JSON manifest actions"; fi
    t_eq "plan did not mutate ledger" "$(cat "$CS_LEDGER")" "$before_ledger"
    out=$(bash "$REPO/catSafety.sh" diff --json 2>/dev/null)
    if printf '%s' "$out" | python3 -c 'import json,sys; o=json.load(sys.stdin); assert o["mode"]=="diff" and "actions" in o'; then
        t_pass "diff JSON shape"
    else t_fail "diff JSON shape"; fi
    t_eq "diff did not mutate ledger" "$(cat "$CS_LEDGER")" "$before_ledger"
}

test_port_range_family_rollback_lock() {
    echo "== test_port_range_family_rollback_lock"
    setup_group ipt iptables 1 yes

    t_check "open ranged tcp both families" cs_open demo tcp 10000 tag both 0 10000-20000
    local line; line=$(tail -1 "$CS_LEDGER")
    local o p n tag ts fam lease rng
    IFS=$'\t' read -r o p n tag ts fam lease rng <<<"$line"
    t_eq "ledger range/port/family" "$o|$p|$n|$fam|$lease|$rng" "demo|tcp|10000|both|0|10000-20000"
    t_has "iptables range rule" "--dport 10000:20000 " "$FAKE_STATE/iptables.rules"
    t_has "ip6tables range rule" "--dport 10000:20000 " "$FAKE_STATE/ip6tables.rules"
    t_check "rule_exists range both" cs_rule_exists tcp 10000 both 10000-20000
    t_check "rule_exists range v4" cs_rule_exists tcp 10000 v4 10000-20000
    t_check "rule_exists range v6" cs_rule_exists tcp 10000 v6 10000-20000

    # Removing the v6 half must make the "both" verification fail (no fake pass).
    : >"$FAKE_STATE/ip6tables.rules"
    t_check_not "rule_exists both fails without v6" cs_rule_exists tcp 10000 both 10000-20000
    t_check "rule_exists v4 still true" cs_rule_exists tcp 10000 v4 10000-20000
    t_check "re-open repairs missing v6 rule" cs_open demo tcp 10000 tag both 0 10000-20000
    t_check "rule_exists both repaired" cs_rule_exists tcp 10000 both 10000-20000
    t_eq "re-open did not duplicate ledger row" "$(ledger_count)" "1"
    t_check "close ranged owner" cs_close demo tcp 10000 both 10000-20000
    t_eq "ledger empty after close" "$(ledger_count)" "0"
    t_no "iptables rule removed" "--dport 10000:20000 " "$FAKE_STATE/iptables.rules"

    # Protocol-specific: opening tcp must not open udp.
    t_check "open tcp only" cs_open proto tcp 8081 tag both 0 ""
    t_has "tcp 8081 rule exists" "-p tcp --dport 8081 " "$FAKE_STATE/iptables.rules"
    t_no "no udp 8081 rule" "-p udp --dport 8081 " "$FAKE_STATE/iptables.rules"
    t_check "close tcp only" cs_close proto tcp 8081 both ""

    # Owner validation and reserved names.
    t_check_not "bad owner rejected" cs_open 'bad owner' tcp 8082 tag
    t_check_not "reserved owner rejected" cs_open ssh tcp 8082 tag
    t_check_not "invalid family rejected" cs_open badfam tcp 8082 tag nope
    t_check_not "protected port rejected" cs_open protected tcp 443 tag

    # v4-only backend: family=both must fail (not pretend), family=v4 works.
    mv "$FAKEBIN/ip6tables" "$FAKEBIN/ip6tables.off"
    t_check_not "open both fails on v4-only backend" cs_open v4only tcp 8083 tag both 0 ""
    t_check "no ledger row after v4-only both failure" bash -c "! grep -q $'^v4only\\t' '$CS_LEDGER'"
    t_no "no v4 rule left after both failure" "catSafety-v4only" "$FAKE_STATE/iptables.rules"
    t_check "open v4 succeeds on v4-only backend" cs_open v4only tcp 8083 tag v4 0 ""
    t_check "v4 rule exists" cs_rule_exists tcp 8083 v4
    t_check_not "v6 rule not claimed" cs_rule_exists tcp 8083 v6
    t_check "close v4 rule" cs_close v4only tcp 8083 v4 ""
    mv "$FAKEBIN/ip6tables.off" "$FAKEBIN/ip6tables"

    # Failure halfway (v6 -I fails) must roll back ledger and the v4 rule.
    export FAKE_IP6TABLES_FAIL=1
    t_check_not "open fails when v6 write fails" cs_open rollback tcp 8084 tag both 0 ""
    unset FAKE_IP6TABLES_FAIL
    t_check "no ledger row after rollback" bash -c "! grep -q $'^rollback\\t' '$CS_LEDGER'"
    t_no "v4 rule rolled back" "catSafety-rollback" "$FAKE_STATE/iptables.rules"
    t_no "v6 rule rolled back" "catSafety-rollback" "$FAKE_STATE/ip6tables.rules"

    # Lock contention: another process holds the flock; open must fail cleanly.
    local lpid
    ( exec 9>"$CS_LOCK_FILE"; flock -x 9; sleep 1 ) &
    lpid=$!
    sleep 0.2
    local old_to="$CS_LOCK_TIMEOUT"
    CS_LOCK_TIMEOUT=0
    t_check_not "open fails while lock held" cs_open locked tcp 8085 tag
    CS_LOCK_TIMEOUT="$old_to"
    wait "$lpid" 2>/dev/null || true
    t_check "no ledger row after lock failure" bash -c "! grep -q $'^locked\\t' '$CS_LEDGER'"
    t_check "open succeeds after lock released" cs_open locked tcp 8085 tag
    t_check "close after lock test" cs_close locked tcp 8085 both ""

    # Owner isolation via iptables comments.
    t_check "open alice same port" cs_open alice tcp 8090 tag both 0 ""
    t_check "open bob same port" cs_open bob tcp 8090 tag both 0 ""
    t_eq "two owners recorded" "$(awk -F'\t' '$2=="tcp"&&$3==8090{n++} END{print n+0}' "$CS_LEDGER")" "2"
    t_check "close alice" cs_close alice tcp 8090 both ""
    t_check "bob ledger remains" cs_ledger_has bob tcp 8090
    t_has "bob rule remains" "catSafety-bob" "$FAKE_STATE/iptables.rules"
    t_no "alice rule removed" "catSafety-alice" "$FAKE_STATE/iptables.rules"
    t_check "close bob" cs_close bob tcp 8090 both ""
    t_check_not "rule gone after bob close" cs_rule_exists tcp 8090 both

    # Partial close: a both/both record narrowed by tcp+v4 must keep every
    # other (proto,family) combination.
    t_check "open both proto and family" cs_open partial both 8088 tag
    t_check "partial close tcp/v4" cs_close partial tcp 8088 v4 ""
    t_check_not "tcp v4 removed" cs_rule_exists tcp 8088 v4
    t_check "tcp v6 remains" cs_rule_exists tcp 8088 v6
    t_check "udp v4 remains" cs_rule_exists udp 8088 v4
    t_check "udp v6 remains" cs_rule_exists udp 8088 v6
    t_check "ledger retained tcp v6 cell" cs_ledger_has partial tcp 8088 v6
    t_check "ledger retained udp v4 cell" cs_ledger_has partial udp 8088 v4
    t_check "close remaining cells" cs_close partial both 8088 ""
    t_check_not "all partial rules gone" cs_rule_exists tcp 8088 both
    t_check_not "all partial udp rules gone" cs_rule_exists udp 8088 both
    t_eq "no partial ledger rows left" "$(awk -F'\t' '$1=="partial"{n++} END{print n+0}' "$CS_LEDGER")" "0"
}

test_cli_tokens_and_old_syntax() {
    echo "== test_cli_tokens_and_old_syntax"
    setup_group cli iptables 1 yes
    local out rc
    out=$(bash "$REPO/catSafety.sh" port open idem 'tcp:8085' --token tok1 --family v4 --json 2>/dev/null)
    rc=$?
    t_eq "port open --json exits 0" "$rc" "0"
    if printf '%s' "$out" | python3 -c '
import json,sys
o=json.load(sys.stdin)
assert o["schema"]==2 and o["ok"] is True and o["action"]=="open"
assert o["owner"]=="idem" and o["proto"]=="tcp" and o["port"]==8085
assert o["family"]=="v4" and o["replayed"] is False
'; then t_pass "port open JSON"; else t_fail "port open JSON"; fi
    t_eq "one ledger row" "$(ledger_count)" "1"
    t_has "v4 rule exists" "catSafety-idem" "$FAKE_STATE/iptables.rules"
    t_no "v6 not opened for --family v4" "catSafety-idem" "$FAKE_STATE/ip6tables.rules"
    t_check "token persisted" test -f "$CS_TOKEN_DIR/tok1"

    out=$(bash "$REPO/catSafety.sh" port open idem 'tcp:8085' --token tok1 --family v4 --json 2>/dev/null)
    rc=$?
    t_eq "idempotent replay exits 0" "$rc" "0"
    if printf '%s' "$out" | python3 -c 'import json,sys; o=json.load(sys.stdin); assert o["replayed"] is True'; then
        t_pass "idempotent replay marked"
    else t_fail "idempotent replay marked"; fi
    t_eq "replay did not duplicate ledger" "$(ledger_count)" "1"
    t_eq "replay did not duplicate rule" "$(grep -Fc -- 'catSafety-idem' "$FAKE_STATE/iptables.rules")" "1"

    out=$(bash "$REPO/catSafety.sh" port open idem 'tcp:8086' --token tok1 --family v4 2>/dev/null)
    rc=$?
    t_check "token reuse with different payload fails" test "$rc" -ne 0
    t_check "conflicting token did not add row" bash -c "! grep -q $'\t8086\t' '$CS_LEDGER'"

    t_check "port close --json" bash -c "bash '$REPO/catSafety.sh' port close idem 'tcp:8085' --family v4 --json >/dev/null 2>&1"
    t_eq "ledger empty after close" "$(ledger_count)" "0"
    t_no "rule removed after close" "catSafety-idem" "$FAKE_STATE/iptables.rules"

    t_check "legacy top-level open syntax" bash -c "bash '$REPO/catSafety.sh' open legacy 8087/tcp >/dev/null 2>&1"
    t_check "legacy top-level close syntax" bash -c "bash '$REPO/catSafety.sh' close legacy 8087/tcp >/dev/null 2>&1"
    t_eq "legacy open/close ledger empty" "$(ledger_count)" "0"
}

test_autoscan_nft_web_docker() {
    echo "== test_autoscan_nft_web_docker"
    setup_group auto iptables 1 yes
    ss_tcp 'LISTEN 0 128 0.0.0.0:22 0.0.0.0:*' 'LISTEN 0 128 0.0.0.0:9999 0.0.0.0:*'
    t_eq "autoscan default mode is report" "$(cs_autoscan_mode)" "report"
    t_eq "autoscan_on means non-off" "$(cs_autoscan_on && echo yes || echo no)" "yes"
    cs_autosync >/dev/null 2>&1 || true
    t_eq "default autosync does not open" "$(ledger_count)" "0"
    t_no "default autosync does not open rules" "9999" "$FAKE_STATE/iptables.rules"
    t_has "report records unmanaged listener" "9999" "$CS_AUTOSCAN_REPORT_FILE"
    t_has "report reason report-only" "report-only" "$CS_AUTOSCAN_REPORT_FILE"

    printf 'tcp 9999\n' >"$CS_AUTOSCAN_ALLOW_FILE"
    cs_autoscan_set allow
    cs_autosync >/dev/null 2>&1 || true
    t_check "allowlist opens listener" cs_ledger_has auto tcp 9999
    t_eq "listener family from binding" "$(awk -F'\t' '$1=="auto"&&$3==9999{print $6}' "$CS_LEDGER")" "v4"
    t_has "v4 rule for allowlisted listener" "catSafety-auto" "$FAKE_STATE/iptables.rules"
    t_no "no v6 rule for v4-only listener" "catSafety-auto" "$FAKE_STATE/ip6tables.rules"

    # Docker published port: record/refuse auto-open, never pretend INPUT filters it.
    printf 'sun-panel\t0.0.0.0:10000->9000/tcp, [::]:10000->9000/tcp\n' >"$FAKE_STATE/docker.ps"
    ss_tcp 'LISTEN 0 128 0.0.0.0:22 0.0.0.0:*' 'LISTEN 0 128 0.0.0.0:9999 0.0.0.0:*' 'LISTEN 0 128 0.0.0.0:10000 0.0.0.0:*'
    printf 'tcp 9999\ntcp 10000\n' >"$CS_AUTOSCAN_ALLOW_FILE"
    cs_autosync >/dev/null 2>&1 || true
    t_check_not "docker-published port not auto-opened" cs_ledger_has auto tcp 10000
    t_has "docker bypass recorded in report" "docker-publish-bypass" "$CS_AUTOSCAN_REPORT_FILE"
    t_has "docker published parsed" "sun-panel" <(cs_docker_published)
    t_has "docker warning mentions INPUT" "INPUT" <(cs_docker_report)

    # UDP allowlist range opens udp only and records v4 family.
    ss_udp 'UNCONN 0 0 0.0.0.0:10001 0.0.0.0:*'
    printf 'tcp 9999\ntcp 10000\nudp 10001-10005\n' >"$CS_AUTOSCAN_ALLOW_FILE"
    cs_autosync >/dev/null 2>&1 || true
    t_check "UDP allowlist range opens listener" cs_ledger_has auto udp 10001
    t_no "UDP allowlist does not open TCP 10001" "tcp --dport 10001 " "$FAKE_STATE/iptables.rules"
    t_has "UDP rule exists" "udp --dport 10001 " "$FAKE_STATE/iptables.rules"

    # v2 JSON includes Docker details and unmanaged listener reporting.
    local out
    out=$(bash "$REPO/catSafety.sh" json --v2 2>/dev/null)
    if printf '%s' "$out" | python3 -c '
import json,sys
o=json.load(sys.stdin)
d=o["docker"]
assert any(x["name"]=="sun-panel" and x["host_port"]==10000 and x["bypass_input"] for x in d["published"])
assert d["warnings"] and "INPUT" in d["warnings"][0]
assert any(x["proto"]=="tcp" and x["port"]==10000 and x["reason"]=="docker-publish-bypass" for x in o["unmanaged_listeners"])
'; then t_pass "json v2 docker and unmanaged listeners"; else t_fail "json v2 docker and unmanaged listeners"; fi

    # Web rules are protocol-aware: TCP 80/443/8443 and UDP/443 only when listening.
    ss_tcp 'LISTEN 0 128 0.0.0.0:22 0.0.0.0:*' 'LISTEN 0 128 0.0.0.0:80 0.0.0.0:*' 'LISTEN 0 128 [::]:443 [::]:*'
    ss_udp 'UNCONN 0 0 0.0.0.0:443 0.0.0.0:*'
    local wr; wr=$(cs_web_rules)
    if [[ "$wr" == *"tcp 80"* && "$wr" == *"tcp 443"* && "$wr" == *"udp 443"* && "$wr" != *"udp 80"* && "$wr" != *"udp 8443"* ]]; then
        t_pass "web rules include QUIC and avoid udp 80/8443"
    else
        t_fail "web rules include QUIC and avoid udp 80/8443 ($wr)"
    fi

    # nft backend: inet table covers both; family-specific rules must be reported honestly.
    setup_group nft nft 1 yes
    ss_tcp 'LISTEN 0 128 0.0.0.0:22 0.0.0.0:*' 'LISTEN 0 128 0.0.0.0:80 0.0.0.0:*' 'LISTEN 0 128 [::]:443 [::]:*'
    ss_udp 'UNCONN 0 0 0.0.0.0:443 0.0.0.0:*'
    t_check "nft rebuild builds table" cs_nft_rebuild
    t_has "nft TCP 80 web rule" 'tcp dport 80 accept' "$FAKE_STATE/nft.catsafety"
    t_has "nft UDP/443 QUIC rule" 'udp dport 443 accept' "$FAKE_STATE/nft.catsafety"
    t_check "nft rule_exists udp 443 both" cs_rule_exists udp 443 both
    t_check "nft rule_exists tcp 80 both" cs_rule_exists tcp 80 both
    t_check "nft open v4-only" cs_open nftv4 tcp 20000 tag v4 0 ""
    t_check "nft open v6-only" cs_open nftv6 tcp 20001 tag v6 0 ""
    t_has "nft has meta v4" 'meta nfproto ipv4 tcp dport 20000 accept' "$FAKE_STATE/nft.catsafety"
    t_has "nft has meta v6" 'meta nfproto ipv6 tcp dport 20001 accept' "$FAKE_STATE/nft.catsafety"
    t_check "nft v4 rule verified" cs_rule_exists tcp 20000 v4
    t_check_not "nft v4 rule not v6" cs_rule_exists tcp 20000 v6
    t_check_not "nft v4 rule not both" cs_rule_exists tcp 20000 both
    t_check "nft open udp range" cs_open nftrng udp 30000 tag both 0 30000-30010
    t_has "nft range rule" 'udp dport 30000-30010 accept' "$FAKE_STATE/nft.catsafety"
    t_check "nft range verified" cs_rule_exists udp 30000 both 30000-30010
    # Owner isolation via ledger rebuild.
    t_check "nft open alice" cs_open alice tcp 20002 tag
    t_check "nft open bob" cs_open bob tcp 20002 tag
    t_check "nft close alice" cs_close alice tcp 20002 both ""
    t_has "nft bob rule retained" 'catSafety-bob' "$FAKE_STATE/nft.catsafety"
    t_no "nft alice rule gone" 'catSafety-alice' "$FAKE_STATE/nft.catsafety"
    # Failed nft load rolls ledger back and leaves old rules intact.
    local before; before=$(cat "$FAKE_STATE/nft.catsafety")
    export FAKE_NFT_FAIL=1
    t_check_not "nft open fails when nft -f fails" cs_open nftfail tcp 20003 tag
    unset FAKE_NFT_FAIL
    t_check "nft failure left no ledger row" bash -c "! grep -q $'^nftfail\\t' '$CS_LEDGER'"
    t_eq "nft failure left rules unchanged" "$(cat "$FAKE_STATE/nft.catsafety")" "$before"
}

test_ufw_family_precision() {
    echo "== test_ufw_family_precision"
    setup_group ufw ufw 1 yes
    ufw_activate
    t_check "ufw open both" cs_open ufwb tcp 21000 tag
    t_check "ufw both rule seen v4+v6" cs_rule_exists tcp 21000 both
    t_check "ufw open v4-only" cs_open ufw4 tcp 21001 tag v4 0 ""
    t_check "ufw v4 rule seen" cs_rule_exists tcp 21001 v4
    t_check_not "ufw v4 rule not v6" cs_rule_exists tcp 21001 v6
    t_check "ufw open v6-only" cs_open ufw6 tcp 21002 tag v6 0 ""
    t_check "ufw v6 rule seen" cs_rule_exists tcp 21002 v6
    t_check_not "ufw v6 rule not v4" cs_rule_exists tcp 21002 v4
    t_check "ufw open range" cs_open ufwrng udp 22000 tag both 0 22000-22010
    t_check "ufw range verified" cs_rule_exists udp 22000 both 22000-22010

    # Shared owner: closing one must not remove the rule while another needs it.
    t_check "ufw open alice" cs_open alice tcp 21003 tag
    t_check "ufw open bob" cs_open bob tcp 21003 tag
    t_check "ufw close alice" cs_close alice tcp 21003 both ""
    t_check "ufw rule remains for bob" cs_rule_exists tcp 21003 both
    t_check "ufw close bob" cs_close bob tcp 21003 both ""
    t_check_not "ufw rule removed after last owner" cs_rule_exists tcp 21003 both

    # Manual user rule for same port with no catSafety comment must survive close.
    ufw allow 21005/tcp >/dev/null 2>&1 || true
    t_check "ufw open over user rule" cs_open overuser tcp 21005 tag
    t_check "ufw close over user rule" cs_close overuser tcp 21005 both ""
    t_check "user rule still present" bash -c "grep -q '\"spec\": \"21005\"' '$FAKE_STATE/ufw.state'"

    # IPv6 disabled: family=both must fail; family=v4 still works and v6 is not claimed.
    setup_group ufw4only ufw 1 no
    ufw_activate
    t_check_not "ufw IPv6 disabled rejects both" cs_open no6 tcp 21004 tag
    t_check "ufw IPv6 disabled leaves no ledger" bash -c "! grep -q $'^no6\\t' '$CS_LEDGER'"
    t_check "ufw IPv6 disabled allows v4" cs_open v4ok tcp 21004 tag v4 0 ""
    t_check_not "ufw v6 capability not claimed" cs_backend_supports_family v6
    t_check_not "ufw v6 rule_exists not true" cs_rule_exists tcp 21004 v6
}

test_verify_and_takeover_manifest() {
    echo "== test_verify_and_takeover_manifest"
    setup_group rep iptables 1 yes
    t_check "open drift ledger row" cs_open drift tcp 23000 tag v4 0 ""
    : >"$FAKE_STATE/iptables.rules"
    local out rc
    out=$(bash "$REPO/catSafety.sh" verify --json 2>/dev/null)
    rc=$?
    t_check "verify fails when ssh/rule missing" test "$rc" -ne 0
    if printf '%s' "$out" | python3 -c '
import json,sys
o=json.load(sys.stdin)
assert o["mode"]=="verify" and o["ok"] is False
names=[c["name"] for c in o["checks"] if not c["ok"]]
assert any(x.startswith("ssh.") for x in names), names
assert any(x.startswith("ledger.") for x in names), names
'; then t_pass "verify JSON lists failures"; else t_fail "verify JSON lists failures"; fi
    # Repair: SSH both families + ledger rule.
    cs_ipt_allow ssh tcp 22 both
    cs_open drift tcp 23000 tag v4 0 ""
    out=$(bash "$REPO/catSafety.sh" verify --json 2>/dev/null)
    rc=$?
    t_eq "verify passes when all checks covered" "$rc" "0"

    # Takeover dry-run/manifest are read-only and do not remove foreign nft table.
    setup_group take nft 0 yes
    cat >"$FAKE_STATE/nft.foreign" <<'NFT'
table inet filter {
  chain input {
    type filter hook input priority 0; policy drop;
  }
}
NFT
    local foreign_before; foreign_before=$(cat "$FAKE_STATE/nft.foreign")
    out=$(bash "$REPO/catSafety.sh" takeover --manifest 2>/dev/null)
    if [[ "$out" == *"catSafety takeover manifest"* && "$out" == *"nft_inet_filter=yes"* ]]; then
        t_pass "takeover manifest reports foreign filter"
    else t_fail "takeover manifest reports foreign filter"; fi
    out=$(bash "$REPO/catSafety.sh" takeover --dry-run 2>/dev/null)
    t_has "dry-run mentions delete-inet-filter option" "--delete-inet-filter" <(printf '%s' "$out")
    t_eq "dry-run does not delete foreign table" "$(cat "$FAKE_STATE/nft.foreign")" "$foreign_before"
    cs_disable_foreign >/dev/null 2>&1 || true
    t_eq "cs_disable_foreign default is no-op for foreign nft" "$(cat "$FAKE_STATE/nft.foreign")" "$foreign_before"
    cs_disable_foreign --delete-inet-filter >/dev/null 2>&1 || true
    t_check_not "explicit delete removes foreign filter" grep -Fq "table inet filter" "$FAKE_STATE/nft.foreign"

    # Verify plan/diff/verify do not modify allow/deny state either.
    local rules_before; rules_before=$(cat "$FAKE_STATE/iptables.rules" 2>/dev/null || true)
    bash "$REPO/catSafety.sh" plan --json >/dev/null 2>&1 || true
    bash "$REPO/catSafety.sh" diff --json >/dev/null 2>&1 || true
    bash "$REPO/catSafety.sh" verify --json >/dev/null 2>&1 || true
    t_eq "report commands do not write iptables rules" "$(cat "$FAKE_STATE/iptables.rules" 2>/dev/null || true)" "$rules_before"
}

test_json_ledger_migration_and_plan
test_port_range_family_rollback_lock
test_cli_tokens_and_old_syntax
test_autoscan_nft_web_docker
test_ufw_family_precision
test_verify_and_takeover_manifest

echo
echo "RESULT PASS=$PASS FAIL=$FAIL"
[[ $FAIL -eq 0 ]]
