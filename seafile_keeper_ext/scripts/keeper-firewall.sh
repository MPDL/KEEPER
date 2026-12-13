#!/bin/bash
# Restricts the internal cluster ports of a KEEPER node with ufw (stage 1:
# everything else stays reachable, default policy "allow incoming").
#
#   keeper-firewall.sh plan             show the rules, change nothing
#   keeper-firewall.sh apply [minutes]  set the rules; ufw switches itself off
#                                       after [minutes] (default 5) unless confirmed
#   keeper-firewall.sh confirm          keep the rules (also after a reboot)
#   keeper-firewall.sh off              disable ufw
#   keeper-firewall.sh status
#
# Keys in the instance ini (space separated IPv4 addresses):
#   ${__FW_NODES__}    KEEPER nodes of this environment
#   ${__FW_PROXIES__}  HAProxy nodes of this environment (database access)
#   ${__FW_MONITORING__}  optional, Icinga hosts which check memcached on the
#                      APP nodes from outside (service "MPCDF MemCached")
# Port 9200 is not handled here: Docker ports bypass ufw, see keeper-service.sh.
# Write ini keys only as ${...} in this file, build.py expands all other forms.

CURR_DIR=$(dirname "$(readlink -f "$0")")
source "${CURR_DIR}/inject_keeper_env.sh" || exit 1

TAG="keeper-fw"
TIMER="keeper-firewall-rollback"

function is_ipv4 () { [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; }

# prints one rule per line: ufw arguments without the comment
function rules () {
    local ip port cache_vip=${__MEMCACHED_SERVER__%%:*} db_vip=${__DB_HOST__%%:*}
    for ip in ${__FW_NODES__} ${cache_vip}; do echo "allow proto tcp from $ip to any port 11211"; done
    if [ "${__NODE_TYPE__}" == "APP" ]; then
        for ip in ${__FW_MONITORING__}; do echo "allow proto tcp from $ip to any port 11211"; done
    fi
    echo "reject 11211/tcp"
    if [ "${__NODE_TYPE__}" == "APP" ]; then
        for port in 4567 4568 4444; do
            for ip in ${__FW_NODES__}; do echo "allow proto tcp from $ip to any port $port"; done
            echo "reject $port/tcp"
        done
        for ip in ${__FW_NODES__} ${__FW_PROXIES__} ${db_vip}; do echo "allow proto tcp from $ip to any port 3306"; done
        echo "reject 3306/tcp"
    fi
    echo "reject 111"
}

function check () {
    local ip own
    [ "${__NODE_TYPE__}" == "SINGLE" ] && err_and_exit "Not meant for a SINGLE node."
    [ -n "${__FW_NODES__}" ] && [ -n "${__FW_PROXIES__}" ] || err_and_exit "The firewall keys are missing in ${PROPERTIES_FILE}."
    [ "${__NODE_TYPE__}" == "APP" ] && [ -z "${__FW_MONITORING__}" ] \
        && warn "No monitoring host configured, the Icinga check of memcached will fail."
    for ip in ${__FW_NODES__} ${__FW_PROXIES__} ${__FW_MONITORING__} ${__MEMCACHED_SERVER__%%:*} ${__DB_HOST__%%:*}; do
        is_ipv4 "$ip" || err_and_exit "Not an IPv4 address: $ip"
    done
    own=$(hostname -I)
    for ip in ${__FW_NODES__}; do [[ " $own " == *" $ip "* ]] && return 0; done
    err_and_exit "This node is not in its own node list, wrong environment?"
}

function foreign_rules () { ufw show added | grep '^ufw ' | grep -v "comment '${TAG}'"; }

function delete_own_rules () {
    local line
    while read -r line; do
        # "ufw <rule> comment '...'" -> "ufw delete <rule>"
        line=${line%% comment *}; eval "ufw delete ${line#ufw }" > /dev/null || warn "Cannot delete: $line"
    done < <(ufw show added | grep "comment '${TAG}'")
}

function need_root () { [ "$(id -u)" -eq 0 ] || err_and_exit "Please run with sudo."; }

case "$1" in
    plan)
        need_root; check
        rules | sed "s/^/ufw /"
        [ -n "$(foreign_rules)" ] && warn "Rules not made by this script:" && foreign_rules
        ;;
    apply)
        need_root; check
        minutes=${2:-5}
        [[ $minutes =~ ^[0-9]+$ ]] && [ "$minutes" -ge 1 ] || err_and_exit "Not a number of minutes: $2"
        [ -n "$(foreign_rules)" ] && foreign_rules && err_and_exit "There are rules not made by this script, remove them first."
        systemctl stop ${TIMER}.timer 2> /dev/null
        # the rollback is armed before anything is changed
        systemd-run --quiet --unit=${TIMER} --on-active=${minutes}m "$(command -v ufw)" --force disable \
            || err_and_exit "Cannot arm the rollback timer, nothing changed."
        ufw default allow incoming > /dev/null && ufw default allow outgoing > /dev/null \
            || err_and_exit "Cannot set the default policy, nothing enabled."
        delete_own_rules
        while read -r rule; do
            ufw $rule comment "${TAG}" > /dev/null || err_and_exit "Rule failed: $rule (ufw not enabled by this run)"
        done < <(rules)
        ufw --force enable || err_and_exit "Cannot enable ufw."
        echo_green "Rules are active. Check the node, then run: $0 confirm"
        echo "Without confirmation ufw is switched off in ${minutes} minutes."
        ;;
    confirm)
        need_root
        ufw status | grep -q '^Status: active' || err_and_exit "ufw is not active, nothing to confirm."
        systemctl stop ${TIMER}.timer 2> /dev/null
        systemctl is-active --quiet ${TIMER}.timer && err_and_exit "Cannot stop the rollback timer."
        echo_green "Confirmed, the rules stay (also after a reboot)."
        ;;
    off)
        need_root
        systemctl stop ${TIMER}.timer 2> /dev/null
        ufw --force disable
        ;;
    status)
        need_root
        ufw status verbose
        systemctl list-timers --no-pager ${TIMER}.timer 2> /dev/null | grep ${TIMER} || echo "No rollback timer."
        ;;
    *)
        sed -n '2,12p' "$0"; exit 1
        ;;
esac
