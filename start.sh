#!/usr/bin/env bash
# Ubuntu Server 26.04 LTS interactive deployment installer
# Run as root: sudo bash ubuntu2604_quickdeploy_en.sh

set -Eeuo pipefail
IFS=$'\n\t'
umask 077

SCRIPT_VERSION="0.3.1"
PROGRAM="QuickDeploy Ubuntu 26.04"
STATE_ROOT="/root/quickdeploy"
CONFIG_SCHEMA_VERSION="3"
LOG_FILE="/var/log/quickdeploy.log"

mkdir -p "$STATE_ROOT"
touch "$LOG_FILE"
chmod 600 "$LOG_FILE"

exec 3>&1

on_error() {
    local exit_code=$?
    local line_no=${1:-unknown}
    printf '\n[ERROR] Installation stopped at line %s (exit code %s).\nLog: %s\n' "$line_no" "$exit_code" "$LOG_FILE" >&2
    exit "$exit_code"
}
trap 'on_error "$LINENO"' ERR

log() {
    printf '[%s] %s\n' "$(date '+%F %T')" "$*" | tee -a "$LOG_FILE" >&3
}

warn() {
    printf '[WARNING] %s\n' "$*" | tee -a "$LOG_FILE" >&2
}

die() {
    printf '[ERROR] %s\n' "$*" | tee -a "$LOG_FILE" >&2
    exit 1
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

require_root() {
    [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Run the script as root: sudo bash $0"
}

require_ubuntu_2604() {
    [[ -r /etc/os-release ]] || die "Missing /etc/os-release."
    # shellcheck disable=SC1091
    source /etc/os-release
    [[ ${ID:-} == "ubuntu" ]] || die "This script supports Ubuntu only."
    [[ ${VERSION_ID:-} == "26.04" ]] || die "Ubuntu 26.04 is required; detected ${VERSION_ID:-unknown version}."
}

apt_install() {
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "$@" >>"$LOG_FILE" 2>&1
}

bootstrap_ui() {
    export DEBIAN_FRONTEND=noninteractive
    log "Updating the APT package index and installing installer tools..."
    apt-get update >>"$LOG_FILE" 2>&1
    apt_install whiptail curl jq ca-certificates dnsutils openssl git rsync acl unzip zip xz-utils gnupg lsb-release cron
}

ui_msg() {
    whiptail --title "$PROGRAM" --msgbox "$1" 20 78
}

ui_invalid() {
    local message=$1
    whiptail --title "$PROGRAM — Invalid value" --msgbox "$message

Correct the value and try again. Use Back to return to the previous section." 20 82
}

ui_yesno() {
    local text=$1
    local default=${2:-yes}
    local args=(--title "$PROGRAM" --yes-button "Yes" --no-button "No" --yesno "$text" 20 78)
    if [[ $default == "no" ]]; then
        args=(--defaultno "${args[@]}")
    fi
    whiptail "${args[@]}"
}

# Questionnaire dialogs use a visible Back button. Return code 10 means
# "go to the previous questionnaire section" and is handled by collect_all().
ui_input() {
    local text=$1
    local default=${2:-}
    local value
    if ! value=$(whiptail --title "$PROGRAM" --ok-button "Next" --cancel-button "Back" --inputbox "$text" 20 78 "$default" 3>&1 1>&2 2>&3); then
        return 10
    fi
    printf '%s' "$value"
}

ui_password() {
    local text=$1
    local value
    if ! value=$(whiptail --title "$PROGRAM" --ok-button "Next" --cancel-button "Back" --passwordbox "$text" 20 78 3>&1 1>&2 2>&3); then
        return 10
    fi
    printf '%s' "$value"
}

ui_menu() {
    local text=$1
    shift
    local value
    if ! value=$(whiptail --title "$PROGRAM" --ok-button "Next" --cancel-button "Back" --menu "$text" 24 90 14 "$@" 3>&1 1>&2 2>&3); then
        return 10
    fi
    printf '%s' "$value"
}

ui_checklist() {
    local text=$1
    shift
    local value
    if ! value=$(whiptail --title "$PROGRAM" --ok-button "Next" --cancel-button "Back" --separate-output --checklist "$text" 28 96 18 "$@" 3>&1 1>&2 2>&3); then
        return 10
    fi
    printf '%s\n' "$value"
}

ui_decision() {
    local text=$1
    local default=${2:-yes}
    local -a items
    if [[ $default == "no" ]]; then
        items=("no" "No" "yes" "Yes" "back" "Back to the previous section")
    else
        items=("yes" "Yes" "no" "No" "back" "Back to the previous section")
    fi
    local value
    if ! value=$(whiptail --title "$PROGRAM" --ok-button "Select" --cancel-button "Back" --menu "$text" 22 86 8 "${items[@]}" 3>&1 1>&2 2>&3); then
        return 10
    fi
    [[ $value != "back" ]] || return 10
    printf '%s' "$value"
}

ui_textbox_content() {
    local title=$1
    local content=$2
    local temp
    temp=$(mktemp)
    printf '%s\n' "$content" >"$temp"
    whiptail --title "$title" --scrolltext --textbox "$temp" 28 100
    rm -f "$temp"
}

validate_slug() {
    [[ $1 =~ ^[a-z][a-z0-9-]{0,62}$ ]]
}

normalize_project_slug() {
    local value=${1,,}
    value=${value#http://}
    value=${value#https://}
    value=${value%%/*}
    value=${value%.git}
    value=$(sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//' <<<"$value")
    [[ -n $value ]] || value="project"
    [[ $value =~ ^[a-z] ]] || value="project-$value"
    value=${value:0:63}
    value=${value%-}
    printf '%s' "$value"
}

git_repository_name() {
    local value=${1%/}
    value=${value##*/}
    value=${value%.git}
    normalize_project_slug "$value"
}

validate_unix_user() {
    [[ $1 =~ ^[a-z_][a-z0-9_-]{0,30}$ ]]
}

validate_db_identifier() {
    [[ $1 =~ ^[A-Za-z][A-Za-z0-9_]{0,62}$ ]]
}

validate_domain() {
    local domain=${1,,}
    [[ $domain =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]
}

validate_ipv4() {
    local ip=$1 IFS=.
    local -a octets
    read -r -a octets <<<"$ip"
    [[ ${#octets[@]} -eq 4 ]] || return 1
    local octet
    for octet in "${octets[@]}"; do
        [[ $octet =~ ^[0-9]{1,3}$ ]] || return 1
        ((10#$octet >= 0 && 10#$octet <= 255)) || return 1
    done
}

validate_port() {
    [[ $1 =~ ^[0-9]+$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535))
}

port_conflict_reason() {
    local port=$1
    local exclude=${2:-none}
    local current_ports

    current_ports=$(detect_ssh_ports 2>/dev/null || true)
    if [[ $exclude != "ssh" ]] && tr ',' '\n' <<<"$current_ports" | grep -Fxq "$port"; then
        printf 'active SSH service'
        return 0
    fi

    if command_exists ss && ss -H -ltn "sport = :$port" 2>/dev/null | grep -q .; then
        if [[ $exclude != "ssh" ]] || ! tr ',' '\n' <<<"$current_ports" | grep -Fxq "$port"; then
            printf 'an existing listening service'
            return 0
        fi
    fi

    if [[ $exclude != "web" ]] && selected WEB && { [[ $port == "80" ]] || [[ $port == "443" ]]; }; then
        printf 'web server (port %s)' "$port"
        return 0
    fi
    if [[ $exclude != "database" ]] && selected DATABASE; then
        if [[ $DB_ENGINE == "mariadb" || $DB_ENGINE == "mysql" ]] && [[ $port == "3306" ]]; then
            printf '%s' "$DB_ENGINE"
            return 0
        fi
        if [[ $DB_ENGINE == "postgresql" && $port == "5432" ]]; then
            printf 'PostgreSQL'
            return 0
        fi
    fi
    if [[ $exclude != "redis" ]] && selected REDIS && [[ $port == "6379" ]]; then
        printf 'Redis'
        return 0
    fi
    if [[ $exclude != "node" && -n ${NODE_PORT:-} && $port == "$NODE_PORT" ]]; then
        printf 'Node.js application'
        return 0
    fi
    if [[ $exclude != "reverb" && -n ${REVERB_PORT:-} && $port == "$REVERB_PORT" ]]; then
        printf 'Laravel Reverb'
        return 0
    fi

    return 1
}

assert_no_port_conflict() {
    local port=$1
    local label=$2
    local exclude=${3:-none}
    local reason
    reason=$(port_conflict_reason "$port" "$exclude" || true)
    [[ -z $reason ]] || die "$label on port $port conflicts with: $reason."
}

validate_hhmm() {
    [[ $1 =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]]
}

random_secret() {
    local length=${1:-40}
    local bytes value
    bytes=$(((length + 1) / 2))
    value=$(openssl rand -hex "$bytes")
    printf '%s' "${value:0:length}"
}

shell_quote() {
    printf '%q' "$1"
}

selected() {
    [[ ${SELECTED[$1]:-0} -eq 1 ]]
}

set_selected() {
    SELECTED[$1]=1
}

detect_public_ipv4() {
    local ip=""
    ip=$(curl -4fsS --max-time 8 https://1.1.1.1/cdn-cgi/trace 2>/dev/null | awk -F= '$1=="ip" {print $2; exit}') || true
    if ! validate_ipv4 "$ip"; then
        ip=$(curl -4fsS --max-time 8 https://api.ipify.org 2>/dev/null) || true
    fi
    validate_ipv4 "$ip" && printf '%s' "$ip"
}

detect_local_ipv4() {
    local ip=""
    ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}') || true
    if ! validate_ipv4 "$ip"; then
        ip=$(hostname -I 2>/dev/null | awk '{print $1}') || true
    fi
    validate_ipv4 "$ip" && printf '%s' "$ip"
}

detect_ssh_ports() {
    local ports=""
    if command_exists sshd; then
        ports=$(sshd -T 2>/dev/null | awk '$1=="port" {print $2}' | sort -nu | paste -sd, -) || true
    fi
    printf '%s' "${ports:-22}"
}

get_php_versions() {
    apt-cache search --names-only '^php[0-9]+\.[0-9]+-fpm$' 2>/dev/null \
        | awk '{print $1}' \
        | sed -E 's/^php([0-9]+\.[0-9]+)-fpm$/\1/' \
        | sort -V -u
}

get_default_php_version() {
    local dependency=""
    dependency=$(apt-cache show php-cli 2>/dev/null | awk -F': ' '$1=="Depends" {print $2; exit}') || true
    grep -oE 'php[0-9]+\.[0-9]+-cli' <<<"$dependency" | head -n1 | sed -E 's/php([0-9]+\.[0-9]+)-cli/\1/'
}

get_php_upstream_latest() {
    local json versions
    json=$(curl -fsSL --max-time 15 'https://www.php.net/releases/?json&max=30' 2>/dev/null) || return 0
    versions=$(jq -r 'if type == "object" then keys[] elif type == "array" then .[] | (.version // empty) else empty end' <<<"$json" 2>/dev/null) || return 0
    grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' <<<"$versions" | sort -V | tail -n1
}

fetch_node_index() {
    NODE_INDEX_FILE=$(mktemp)
    NODE_SCHEDULE_FILE=$(mktemp)
    curl -fsSL --max-time 20 https://nodejs.org/dist/index.json -o "$NODE_INDEX_FILE" || die "Failed to download the Node.js version list from nodejs.org."
    jq -e 'type == "array" and length > 0' "$NODE_INDEX_FILE" >/dev/null || die "Invalid Node.js version list."

    if curl -fsSL --max-time 20 https://raw.githubusercontent.com/nodejs/Release/main/schedule.json -o "$NODE_SCHEDULE_FILE" \
        && jq -e 'type == "object"' "$NODE_SCHEDULE_FILE" >/dev/null; then
        NODE_SUPPORTED_MAJORS_JSON=$(jq -c --arg today "$(date +%F)" '
          [to_entries[]
           | select(.value.start <= $today and .value.end >= $today)
           | (.key | ltrimstr("v") | tonumber)]
        ' "$NODE_SCHEDULE_FILE")
    else
        warn "Failed to download the Node.js support schedule; the list will be limited to Current and the highest LTS lines from index.json."
        NODE_SUPPORTED_MAJORS_JSON='[]'
    fi
}

get_node_recommended_version() {
    local major=""
    if [[ $NODE_SUPPORTED_MAJORS_JSON != "[]" ]]; then
        major=$(jq -r --arg today "$(date +%F)" '
          [to_entries[]
           | select(.value.lts != false and .value.lts <= $today and .value.end >= $today)
           | (.key | ltrimstr("v") | tonumber)]
          | if length > 0 then max else empty end
        ' "$NODE_SCHEDULE_FILE")
    fi
    if [[ -n $major ]]; then
        jq -r --arg major "$major" '[.[] | select((.version | ltrimstr("v") | split(".")[0]) == $major)][0].version | ltrimstr("v")' "$NODE_INDEX_FILE"
    else
        jq -r '[.[] | select(.lts != false)][0].version | ltrimstr("v")' "$NODE_INDEX_FILE"
    fi
}

get_node_latest_version() {
    jq -r '.[0].version | ltrimstr("v")' "$NODE_INDEX_FILE"
}

get_node_menu_items() {
    local recommended latest supported
    recommended=$(get_node_recommended_version)
    latest=$(get_node_latest_version)
    supported=$NODE_SUPPORTED_MAJORS_JSON
    jq -r --arg recommended "$recommended" --arg latest "$latest" --argjson supported "$supported" '
      reduce (
        .[]
        | (.version | ltrimstr("v") | split(".")[0] | tonumber) as $major
        | select(
            .version == ("v" + $latest)
            or (($supported | length) > 0 and ($supported | index($major)) != null)
            or (($supported | length) == 0 and .lts != false)
          )
        | {version:(.version|ltrimstr("v")), lts:.lts, date:.date}
      ) as $item ({};
        ($item.version | split(".")[0]) as $major
        | if has($major) then . else .[$major] = $item end
      )
      | [.[]]
      | sort_by(.version | split(".")[0] | tonumber)
      | reverse
      | .[0:8]
      | .[]
      | .version,
        ((if .version == $recommended then "LTS — recommended"
          elif .version == $latest then "Current — latest"
          elif .lts != false then "LTS / Maintenance (" + (.lts|tostring) + ")"
          else "Current"
          end) + " | " + .date)
    ' "$NODE_INDEX_FILE"
}

collect_components() {
    declare -gA SELECTED=()
    local raw item
    raw=$(ui_checklist \
        "Select the components to configure. Use Back at any later screen to return to the previous section." \
        "WEB" "Web server: Nginx / Apache / Caddy" ON \
        "DATABASE" "Database: MariaDB / MySQL / PostgreSQL" ON \
        "PHP" "PHP-FPM and extensions" ON \
        "NODE" "Node.js with version selection" ON \
        "PNPM" "pnpm" ON \
        "COMPOSER" "Composer" ON \
        "REDIS" "Redis Server and PHP extension" ON \
        "REVERB" "Laravel Reverb + reverse proxy" OFF \
        "GIT" "Git cloning and automatic deployment" ON \
        "GIT_SSH_KEY" "ED25519 SSH key for Bitbucket/GitHub/GitLab" ON \
        "SSL" "Local HTTPS: Let's Encrypt / automatic Caddy TLS" ON \
        "UFW" "UFW firewall" ON \
        "FAIL2BAN" "Fail2ban" ON \
        "SSH_HARDEN" "Server SSH configuration and hardening" ON \
        "CRON" "Laravel scheduler or custom cron entry" ON \
        "QUEUE" "Laravel queues" OFF \
        "BACKUPS" "Application and database backups" ON) || return 10

    while IFS= read -r item; do
        [[ -n $item ]] && set_selected "$item"
    done <<<"$raw"

    if selected REVERB || selected QUEUE; then
        set_selected PHP
        set_selected COMPOSER
    fi
    selected COMPOSER && set_selected PHP
    if selected REVERB || selected SSL; then
        set_selected WEB
    fi
    selected PNPM && set_selected NODE
    selected GIT_SSH_KEY && set_selected GIT
    return 0
}

collect_project() {
    local project_default="my-app" repository_folder="" project_input=""

    GIT_REPO=${GIT_REPO:-}
    if selected GIT; then
        while true; do
            GIT_REPO=$(ui_input "Git repository URL (for a deployment SSH key, use git@host:owner/repo.git):" "$GIT_REPO") || return 10
            if [[ -z $GIT_REPO ]]; then
                ui_invalid "The repository URL is required."
                continue
            fi
            repository_folder=$(git_repository_name "$GIT_REPO")
            if ! validate_slug "$repository_folder"; then
                ui_invalid "A safe project directory could not be derived from this repository URL:\n\n$GIT_REPO"
                continue
            fi
            if selected GIT_SSH_KEY && [[ -z $(extract_git_host "$GIT_REPO") ]]; then
                ui_invalid "A deployment SSH key was selected, but this is not an SSH repository URL.\n\nUse a URL such as:\ngit@bitbucket.org:owner/repository.git"
                continue
            fi
            break
        done
        project_default=$repository_folder
    fi

    while true; do
        project_input=$(ui_input "Project identifier or domain. Dots, spaces, and underscores are converted to hyphens:" "${PROJECT_SLUG:-$project_default}") || return 10
        PROJECT_SLUG=$(normalize_project_slug "$project_input")
        if ! validate_slug "$PROJECT_SLUG"; then
            ui_invalid "The project identifier could not be converted to a safe value. It must start with a letter and contain only lowercase letters, digits, and hyphens."
            continue
        fi
        break
    done

    if [[ ${project_input,,} != "$PROJECT_SLUG" ]]; then
        ui_msg "The project identifier will be stored as: $PROJECT_SLUG"
    fi

    while true; do
        PROJECT_NAME=$(ui_input "Human-readable project name:" "${PROJECT_NAME:-$PROJECT_SLUG}") || return 10
        [[ -n ${PROJECT_NAME//[[:space:]]/} ]] && break
        ui_invalid "The human-readable project name cannot be empty."
    done

    while true; do
        APP_TYPE=$(ui_menu "Application type to deploy:" \
            "laravel" "Laravel / PHP + optional Node frontend" \
            "php" "Standard PHP application" \
            "node" "Node.js application behind a reverse proxy" \
            "static" "Static HTML/JavaScript website or SPA" \
            "none" "Services only, without an application") || return 10

        if selected REVERB && [[ $APP_TYPE != "laravel" ]]; then
            ui_invalid "Laravel Reverb was selected, so the application type must be Laravel."
            continue
        fi
        if selected QUEUE && [[ $APP_TYPE != "laravel" ]]; then
            ui_invalid "Laravel queues were selected, so the application type must be Laravel."
            continue
        fi
        break
    done

    if [[ $APP_TYPE == "laravel" ]]; then
        set_selected PHP
        set_selected COMPOSER
    elif [[ $APP_TYPE == "php" ]]; then
        set_selected PHP
    elif [[ $APP_TYPE == "node" ]]; then
        set_selected NODE
    fi

    while true; do
        DEPLOY_USER=$(ui_input "Deployment system user:" "${DEPLOY_USER:-deploy}") || return 10
        if ! validate_unix_user "$DEPLOY_USER"; then
            ui_invalid "Invalid Linux username. Use 1–31 characters: lowercase letters, digits, underscores, or hyphens; start with a lowercase letter or underscore."
            continue
        fi
        if [[ $DEPLOY_USER == "root" ]]; then
            ui_invalid "The deployment user cannot be root. Enter a separate unprivileged account, for example deploy."
            continue
        fi
        break
    done

    if selected GIT; then
        APP_PATH="/var/www/$repository_folder"
        ui_msg "The application directory was derived automatically from the Git repository:\n\n$APP_PATH"
    else
        while true; do
            APP_PATH=$(ui_input "Application directory (must be an absolute path without spaces):" "${APP_PATH:-/var/www/$PROJECT_SLUG}") || return 10
            if [[ $APP_PATH =~ ^/[A-Za-z0-9._/-]+$ && $APP_PATH != "/" && $APP_PATH != *"/../"* && $APP_PATH != */.. ]]; then
                break
            fi
            ui_invalid "The application directory must be an absolute path without spaces or '..' path segments.\n\nExample: /var/www/$PROJECT_SLUG"
        done
    fi
    return 0
}

collect_network_and_domain() {
    DETECTED_PUBLIC_IP=""
    DETECTED_LOCAL_IP=$(detect_local_ipv4 || true)
    LOCAL_IPV6S=$(ip -6 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | sort -u | paste -sd, -) || true

    NETWORK_MODE=$(ui_menu "How is this server reached by users?" \
        "direct" "Directly from the Internet / normal public DNS" \
        "reverse_proxy" "Behind Nginx Proxy Manager or another reverse proxy on the LAN") || return 10

    PUBLIC_IP=""
    REVERSE_PROXY_IP=""
    EXTERNAL_SCHEME="http"

    local bind_mode public_mode alias invalid_alias
    if [[ $NETWORK_MODE == "reverse_proxy" ]]; then
        set_selected WEB
        if selected SSL; then
            unset 'SELECTED[SSL]'
            ui_msg "Local certificate installation has been disabled. The upstream reverse proxy will terminate HTTPS."
        fi

        while true; do
            bind_mode=$(ui_menu "Backend bind address. Detected LAN address: ${DETECTED_LOCAL_IP:-none}." \
                "detected" "Use the detected local/LAN address — recommended" \
                "all" "0.0.0.0 — all interfaces" \
                "manual" "Enter a local address manually") || return 10
            case "$bind_mode" in
                all) BIND_IP="0.0.0.0"; break ;;
                detected)
                    if [[ -z $DETECTED_LOCAL_IP ]]; then
                        ui_invalid "No local IPv4 address was detected. Choose manual mode and enter an address assigned to this server."
                        continue
                    fi
                    BIND_IP=$DETECTED_LOCAL_IP
                    break
                    ;;
                manual)
                    while true; do
                        BIND_IP=$(ui_input "Enter the local IPv4 bind address:" "$DETECTED_LOCAL_IP") || return 10
                        if ! validate_ipv4 "$BIND_IP"; then
                            ui_invalid "Invalid IPv4 address: $BIND_IP"
                            continue
                        fi
                        if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$BIND_IP"; then
                            ui_invalid "Address $BIND_IP is not assigned to any local interface on this server."
                            continue
                        fi
                        break
                    done
                    break
                    ;;
            esac
        done

        while true; do
            REVERSE_PROXY_IP=$(ui_input "IPv4 address of Nginx Proxy Manager / reverse proxy. Leave empty only if UFW may allow port 80 from any source:" "${REVERSE_PROXY_IP:-}") || return 10
            [[ -z $REVERSE_PROXY_IP ]] && break
            validate_ipv4 "$REVERSE_PROXY_IP" && break
            ui_invalid "Invalid reverse proxy IPv4 address: $REVERSE_PROXY_IP"
        done

        EXTERNAL_SCHEME=$(ui_menu "Public protocol used by the domain at the reverse proxy:" \
            "https" "HTTPS — recommended; certificate is managed by the proxy" \
            "http" "HTTP only") || return 10
        DOMAIN_MODE="domain"
    else
        DETECTED_PUBLIC_IP=$(detect_public_ipv4 || true)
        while true; do
            public_mode=$(ui_menu "Public IPv4 address used by the domain DNS. Detected: ${DETECTED_PUBLIC_IP:-none}." \
                "detected" "Use the automatically detected public IP" \
                "manual" "Enter the public IP manually") || return 10
            if [[ $public_mode == "detected" ]]; then
                if [[ -z $DETECTED_PUBLIC_IP ]]; then
                    ui_invalid "No public IPv4 address was detected. Select manual mode and enter the public IP."
                    continue
                fi
                PUBLIC_IP=$DETECTED_PUBLIC_IP
                break
            fi
            while true; do
                PUBLIC_IP=$(ui_input "Enter the public IPv4 address:" "$DETECTED_PUBLIC_IP") || return 10
                validate_ipv4 "$PUBLIC_IP" && break
                ui_invalid "Invalid public IPv4 address: $PUBLIC_IP"
            done
            break
        done

        while true; do
            bind_mode=$(ui_menu "Local service bind address. Detected interface address: ${DETECTED_LOCAL_IP:-none}." \
                "all" "0.0.0.0 — all interfaces (recommended for web services)" \
                "detected" "Use the detected local address" \
                "manual" "Enter a local address manually") || return 10
            case "$bind_mode" in
                all) BIND_IP="0.0.0.0"; break ;;
                detected)
                    if [[ -z $DETECTED_LOCAL_IP ]]; then
                        ui_invalid "No local IPv4 address was detected. Choose manual mode."
                        continue
                    fi
                    BIND_IP=$DETECTED_LOCAL_IP
                    break
                    ;;
                manual)
                    while true; do
                        BIND_IP=$(ui_input "Enter the local IPv4 bind address:" "$DETECTED_LOCAL_IP") || return 10
                        if ! validate_ipv4 "$BIND_IP"; then
                            ui_invalid "Invalid local IPv4 address: $BIND_IP"
                            continue
                        fi
                        if ! ip -4 -o addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$BIND_IP"; then
                            ui_invalid "Address $BIND_IP is not assigned to any local interface on this server."
                            continue
                        fi
                        break
                    done
                    break
                    ;;
            esac
        done

        while true; do
            DOMAIN_MODE=$(ui_menu "Application access method:" \
                "domain" "DNS domain" \
                "ip" "IP address only, without a domain") || return 10
            if [[ $DOMAIN_MODE == "ip" ]] && selected REVERB; then
                ui_invalid "Public Laravel Reverb/WebSocket access requires a domain. Select DNS domain or go Back and disable Reverb."
                continue
            fi
            break
        done
        selected SSL && EXTERNAL_SCHEME="https" || EXTERNAL_SCHEME="http"
    fi

    DOMAIN=""
    DOMAIN_ALIASES=""
    if [[ $DOMAIN_MODE == "domain" ]]; then
        while true; do
            DOMAIN=$(ui_input "Primary domain, without https:// (for example app.example.com):" "${DOMAIN:-}") || return 10
            DOMAIN=${DOMAIN,,}
            validate_domain "$DOMAIN" && break
            ui_invalid "Invalid domain: $DOMAIN\n\nEnter only the hostname, without http://, https://, a path, or a port."
        done
        while true; do
            DOMAIN_ALIASES=$(ui_input "Additional domains separated by commas, or leave empty:" "${DOMAIN_ALIASES:-}") || return 10
            DOMAIN_ALIASES=${DOMAIN_ALIASES,,}
            DOMAIN_ALIASES=${DOMAIN_ALIASES// /}
            invalid_alias=""
            if [[ -n $DOMAIN_ALIASES ]]; then
                IFS=',' read -r -a _aliases <<<"$DOMAIN_ALIASES"
                for alias in "${_aliases[@]}"; do
                    if ! validate_domain "$alias"; then invalid_alias=$alias; break; fi
                done
            fi
            [[ -z $invalid_alias ]] && break
            ui_invalid "Invalid additional domain: $invalid_alias\n\nEnter comma-separated hostnames without protocols or paths."
        done
    else
        if selected SSL; then
            unset 'SELECTED[SSL]'
            ui_msg "Local HTTPS was disabled because IP-only mode was selected."
        fi
    fi
    return 0
}

collect_web() {
    WEB_SERVER="none"
    if selected WEB; then
        local network_hint=""
        [[ ${NETWORK_MODE:-direct} == "reverse_proxy" ]] && network_hint=" Nginx is recommended as a backend behind Nginx Proxy Manager."
        WEB_SERVER=$(ui_menu "Select the web server.$network_hint" \
            "nginx" "Nginx — recommended for Laravel/PHP and proxying" \
            "apache" "Apache HTTP Server" \
            "caddy" "Caddy — automatic HTTPS only in direct mode") || return 10
    fi
    return 0
}

collect_database() {
    DB_ENGINE="none"
    DB_NAME=""
    DB_USER=""
    DB_PASSWORD=""
    if selected DATABASE; then
        DB_ENGINE=$(ui_menu "Select the database engine:" \
            "mariadb" "MariaDB" \
            "mysql" "MySQL" \
            "postgresql" "PostgreSQL") || return 10
        while true; do
            DB_NAME=$(ui_input "Database name:" "${DB_NAME:-${PROJECT_SLUG//-/_}}") || return 10
            validate_db_identifier "$DB_NAME" && break
            ui_invalid "Invalid database name. Start with a letter and use only letters, digits, and underscores; maximum 63 characters."
        done
        while true; do
            DB_USER=$(ui_input "Database user:" "${DB_USER:-${PROJECT_SLUG//-/_}_app}") || return 10
            validate_db_identifier "$DB_USER" && break
            ui_invalid "Invalid database user. Start with a letter and use only letters, digits, and underscores; maximum 63 characters."
        done
        DB_PASSWORD=$(random_secret 40)
    fi
    return 0
}

collect_php() {
    PHP_VERSION=""
    PHP_BIN=""
    PHP_FPM_SOCKET=""
    PHP_UPSTREAM_LATEST=""
    if selected PHP; then
        mapfile -t php_versions < <(get_php_versions)
        ((${#php_versions[@]} > 0)) || die "No PHP-FPM packages were found in the configured APT repositories."
        local default_php latest_php
        default_php=$(get_default_php_version || true)
        latest_php=${php_versions[-1]}
        PHP_UPSTREAM_LATEST=$(get_php_upstream_latest || true)
        local -a menu_items=()
        local version label
        for version in "${php_versions[@]}"; do
            label="Available in APT"
            [[ $version == "$default_php" ]] && label="Recommended by Ubuntu (default)"
            [[ $version == "$latest_php" && $version != "$default_php" ]] && label="Latest available in APT"
            menu_items+=("$version" "$label")
        done
        PHP_VERSION=$(ui_menu "PHP versions detected in active Ubuntu repositories. Ubuntu recommended/default: ${default_php:-none}; highest installable from APT: $latest_php; latest stable upstream: ${PHP_UPSTREAM_LATEST:-could not be checked}." "${menu_items[@]}") || return 10
        PHP_BIN="/usr/bin/php${PHP_VERSION}"
        PHP_FPM_SOCKET="/run/php/php${PHP_VERSION}-fpm.sock"
    fi
    return 0
}

collect_node() {
    NODE_VERSION=""
    NODE_RECOMMENDED=""
    NODE_LATEST=""
    NODE_PREFIX=""
    NODE_BIN=""
    NPM_BIN=""
    if selected NODE; then
        fetch_node_index
        NODE_RECOMMENDED=$(get_node_recommended_version)
        NODE_LATEST=$(get_node_latest_version)
        mapfile -t node_menu < <(get_node_menu_items)
        NODE_VERSION=$(ui_menu "Node.js from the official nodejs.org distribution. Recommended production version: $NODE_RECOMMENDED LTS; latest Current: $NODE_LATEST." "${node_menu[@]}") || return 10
        local node_arch
        case "$(uname -m)" in
            x86_64) node_arch="x64" ;;
            aarch64|arm64) node_arch="arm64" ;;
            *) die "Unsupported architecture for the Node.js binary distribution: $(uname -m)" ;;
        esac
        NODE_PREFIX="/opt/nodejs/node-v${NODE_VERSION}-linux-${node_arch}"
        NODE_BIN="$NODE_PREFIX/bin/node"
        NPM_BIN="$NODE_PREFIX/bin/npm"
        rm -f "${NODE_INDEX_FILE:-}" "${NODE_SCHEDULE_FILE:-}"
    fi
    return 0
}

collect_git() {
    GIT_REPO=${GIT_REPO:-}
    GIT_BRANCH=""
    GIT_PROVIDER="none"
    GIT_HOST=""
    GIT_SSH_USER="git"
    GIT_SSH_PORT="22"
    GIT_KEY_PATH=""
    GIT_CLONE_NOW=0
    GIT_RUN_MIGRATIONS=0
    GIT_RUN_BUILD=0
    GIT_DEPLOY_TRIGGER="manual"
    GIT_POLL_MINUTES="5"
    GIT_SSH_PASSPHRASE=""

    if selected GIT; then
        if [[ -z $GIT_REPO ]]; then
            while true; do
                GIT_REPO=$(ui_input "Git repository URL (for an SSH key, use git@host:owner/repo.git):" "") || return 10
                [[ -n $GIT_REPO ]] && break
                ui_invalid "The repository URL is required."
            done
        fi
        while true; do
            GIT_BRANCH=$(ui_input "Deployment branch:" "${GIT_BRANCH:-main}") || return 10
            if [[ $GIT_BRANCH =~ ^[A-Za-z0-9._/-]+$ && $GIT_BRANCH != -* ]]; then break; fi
            ui_invalid "Invalid branch name. Use letters, digits, dots, underscores, slashes, or hyphens; it cannot start with a hyphen."
        done

        local decision
        decision=$(ui_decision "Clone the project during this installation?" yes) || return 10
        [[ $decision == "yes" ]] && GIT_CLONE_NOW=1

        GIT_DEPLOY_TRIGGER=$(ui_menu "How should future deployments be triggered?" \
            "manual" "Manual deployment command" \
            "cron" "Automatically poll the repository using cron") || return 10
        if [[ $GIT_DEPLOY_TRIGGER == "cron" ]]; then
            GIT_POLL_MINUTES=$(ui_menu "How often should the installer check for a new commit?" \
                "1" "Every 1 minute" \
                "5" "Every 5 minutes — recommended" \
                "10" "Every 10 minutes" \
                "15" "Every 15 minutes" \
                "30" "Every 30 minutes") || return 10
            if ((GIT_CLONE_NOW == 0)); then
                GIT_CLONE_NOW=1
                ui_msg "Automatic deployment requires a local repository copy, so the project will be cloned during installation."
            fi
        fi

        if selected GIT_SSH_KEY; then
            GIT_PROVIDER=$(ui_menu "Where will the public deployment key be added?" \
                "bitbucket" "Bitbucket Cloud — Repository access key" \
                "github" "GitHub — Deploy key" \
                "gitlab" "GitLab — Deploy key" \
                "custom" "Another Git SSH server") || return 10
            GIT_HOST=$(extract_git_host "$GIT_REPO")
            if [[ -z $GIT_HOST ]]; then
                ui_invalid "The repository URL is not an SSH URL, so an SSH deployment key cannot be used. Go Back to Project and enter a URL such as git@bitbucket.org:owner/repository.git."
                return 10
            fi
            GIT_SSH_USER=$(extract_git_user "$GIT_REPO")
            GIT_SSH_PORT=$(extract_git_port "$GIT_REPO")
            if [[ $GIT_PROVIDER == "custom" ]]; then
                while true; do
                    GIT_SSH_PORT=$(ui_input "Git server SSH port:" "$GIT_SSH_PORT") || return 10
                    validate_port "$GIT_SSH_PORT" && break
                    ui_invalid "Invalid Git server SSH port. Enter a number from 1 to 65535."
                done
            fi
            GIT_KEY_PATH="/home/$DEPLOY_USER/.ssh/id_ed25519_${PROJECT_SLUG//-/_}"
            if [[ $GIT_DEPLOY_TRIGGER == "cron" ]]; then
                GIT_SSH_PASSPHRASE=""
                ui_msg "A dedicated key without a passphrase will be generated for automatic cron deployment. Grant it only the required repository permissions, preferably read-only."
            else
                decision=$(ui_decision "Generate a dedicated deployment key without a passphrase?" yes) || return 10
                if [[ $decision == "yes" ]]; then
                    GIT_SSH_PASSPHRASE=""
                else
                    while true; do
                        GIT_SSH_PASSPHRASE=$(ui_password "Enter the SSH key passphrase. Manual deployment will require a working ssh-agent:") || return 10
                        [[ -n $GIT_SSH_PASSPHRASE ]] && break
                        ui_invalid "The key passphrase cannot be empty in the selected mode."
                    done
                fi
            fi
        fi

        if [[ $APP_TYPE == "laravel" ]]; then
            decision=$(ui_decision "Should deployment run php artisan migrate --force?" no) || return 10
            [[ $decision == "yes" ]] && GIT_RUN_MIGRATIONS=1
        fi
        if selected NODE; then
            decision=$(ui_decision "Should deployment install dependencies and build the Node/pnpm frontend?" yes) || return 10
            [[ $decision == "yes" ]] && GIT_RUN_BUILD=1
        fi
    fi
    return 0
}

extract_git_host() {
    local url=$1
    if [[ $url =~ ^[^@]+@([^:]+): ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    elif [[ $url =~ ^ssh://[^@]+@([^/:]+) ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    else
        printf ''
    fi
}

extract_git_user() {
    local url=$1
    if [[ $url =~ ^([^@:/]+)@[^:]+: ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    elif [[ $url =~ ^ssh://([^@/]+)@ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    else
        printf 'git'
    fi
}

extract_git_port() {
    local url=$1
    if [[ $url =~ ^ssh://[^@]+@[^/:]+:([0-9]+)/ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    else
        printf '22'
    fi
}

collect_runtime() {
    PROCESS_MANAGER="none"
    NODE_PORT=""
    NODE_START_COMMAND=""
    QUEUE_WORKERS=0
    QUEUE_NAMES="default"
    QUEUE_TRIES=3
    QUEUE_TIMEOUT=90
    REVERB_DOMAIN=""
    REVERB_PORT="8080"
    REVERB_APP_ID=""
    REVERB_APP_KEY=""
    REVERB_APP_SECRET=""

    if [[ $APP_TYPE == "node" ]]; then
        while true; do
            NODE_PORT=$(ui_input "Internal Node.js application port:" "${NODE_PORT:-3000}") || return 10
            if ! validate_port "$NODE_PORT"; then
                ui_invalid "Invalid Node.js port. Enter a number from 1 to 65535."
                continue
            fi
            local reason
            reason=$(port_conflict_reason "$NODE_PORT" "node" || true)
            if [[ -n $reason ]]; then
                ui_invalid "Node.js port $NODE_PORT conflicts with $reason. Enter another port."
                continue
            fi
            break
        done
        local default_node_start="npm start"
        selected PNPM && default_node_start="pnpm start"
        while true; do
            NODE_START_COMMAND=$(ui_input "Node.js start command executed in the application directory:" "${NODE_START_COMMAND:-$default_node_start}") || return 10
            [[ -n ${NODE_START_COMMAND//[[:space:]]/} ]] && break
            ui_invalid "The Node.js start command is required."
        done
    fi

    if selected QUEUE; then
        while true; do
            QUEUE_WORKERS=$(ui_input "Number of Laravel queue worker processes:" "${QUEUE_WORKERS:-2}") || return 10
            [[ $QUEUE_WORKERS =~ ^[1-9][0-9]?$ ]] && break
            ui_invalid "The number of workers must be between 1 and 99."
        done
        while true; do
            QUEUE_NAMES=$(ui_input "Queue names separated by commas:" "${QUEUE_NAMES:-default}") || return 10
            [[ $QUEUE_NAMES =~ ^[A-Za-z0-9_,.-]+$ ]] && break
            ui_invalid "Invalid queue list. Use letters, digits, underscores, commas, dots, or hyphens."
        done
        while true; do
            QUEUE_TRIES=$(ui_input "Number of job attempts:" "${QUEUE_TRIES:-3}") || return 10
            [[ $QUEUE_TRIES =~ ^[1-9][0-9]*$ ]] && break
            ui_invalid "The number of attempts must be a positive integer."
        done
        while true; do
            QUEUE_TIMEOUT=$(ui_input "Job timeout in seconds:" "${QUEUE_TIMEOUT:-90}") || return 10
            [[ $QUEUE_TIMEOUT =~ ^[1-9][0-9]*$ ]] && break
            ui_invalid "The timeout must be a positive integer in seconds."
        done
    fi

    if selected REVERB; then
        while true; do
            REVERB_DOMAIN=$(ui_input "Separate domain for Laravel Reverb/WebSocket:" "${REVERB_DOMAIN:-reverb.$DOMAIN}") || return 10
            REVERB_DOMAIN=${REVERB_DOMAIN,,}
            if ! validate_domain "$REVERB_DOMAIN"; then
                ui_invalid "Invalid Reverb domain. Enter only a hostname without protocol, path, or port."
                continue
            fi
            if [[ $REVERB_DOMAIN == "$DOMAIN" ]]; then
                ui_invalid "The Reverb domain must be different from the primary application domain."
                continue
            fi
            break
        done
        while true; do
            REVERB_PORT=$(ui_input "Internal Reverb port:" "${REVERB_PORT:-8080}") || return 10
            if ! validate_port "$REVERB_PORT"; then
                ui_invalid "Invalid Reverb port. Enter a number from 1 to 65535."
                continue
            fi
            local reason
            reason=$(port_conflict_reason "$REVERB_PORT" "reverb" || true)
            if [[ -n $reason ]]; then
                ui_invalid "Reverb port $REVERB_PORT conflicts with $reason. Enter another port."
                continue
            fi
            break
        done
        REVERB_APP_ID=$(random_secret 12)
        REVERB_APP_KEY=$(random_secret 32)
        REVERB_APP_SECRET=$(random_secret 48)
    fi

    if [[ $APP_TYPE == "node" ]] || selected QUEUE || selected REVERB; then
        PROCESS_MANAGER=$(ui_menu "Long-running process manager:" \
            "systemd" "systemd — recommended, without an additional layer" \
            "supervisor" "Supervisor") || return 10
    fi
    return 0
}

collect_ssl() {
    SSL_EMAIL=""
    SSL_DNS_OK=0

    if [[ ${NETWORK_MODE:-direct} == "reverse_proxy" ]]; then
        if selected SSL; then unset 'SELECTED[SSL]'; fi
        return 0
    fi

    if selected SSL; then
        if [[ $DOMAIN_MODE != "domain" ]]; then
            ui_invalid "Local HTTPS requires a domain. Go Back to Network and domain, select DNS domain, or disable SSL in Components."
            return 10
        fi
        while true; do
            SSL_EMAIL=$(ui_input "Email address for Let's Encrypt / ACME:" "${SSL_EMAIL:-}") || return 10
            [[ $SSL_EMAIL =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] && break
            ui_invalid "Invalid ACME email address: $SSL_EMAIL"
        done

        while true; do
            local domains=("$DOMAIN") alias resolved resolved6 ipv6 report=""
            if [[ -n $DOMAIN_ALIASES ]]; then
                IFS=',' read -r -a _aliases <<<"$DOMAIN_ALIASES"
                domains+=("${_aliases[@]}")
            fi
            [[ -n $REVERB_DOMAIN ]] && domains+=("$REVERB_DOMAIN")

            SSL_DNS_OK=1
            report=""
            for alias in "${domains[@]}"; do
                resolved=$(dig +short A "$alias" | sort -u | paste -sd, -) || true
                resolved6=$(dig +short AAAA "$alias" | sort -u | paste -sd, -) || true
                report+="$alias A -> ${resolved:-no A record}\n"
                report+="$alias AAAA -> ${resolved6:-no AAAA record}\n"
                if ! tr ',' '\n' <<<"$resolved" | grep -Fxq "$PUBLIC_IP"; then SSL_DNS_OK=0; fi
                if [[ -n $resolved6 ]]; then
                    IFS=',' read -r -a _resolved6 <<<"$resolved6"
                    for ipv6 in "${_resolved6[@]}"; do
                        if ! tr ',' '\n' <<<"$LOCAL_IPV6S" | grep -Fxq "$ipv6"; then SSL_DNS_OK=0; fi
                    done
                fi
            done
            report+="\nExpected public IPv4: $PUBLIC_IP\n"
            report+="Local global IPv6 addresses: ${LOCAL_IPV6S:-none}"
            ui_textbox_content "DNS verification" "$report"

            if ((SSL_DNS_OK == 1)); then
                EXTERNAL_SCHEME="https"
                break
            fi

            local dns_action
            dns_action=$(ui_menu "At least one DNS A/AAAA record does not point to this server. What should the installer do?" \
                "retry" "Check DNS again after you correct the records" \
                "without_ssl" "Continue without local HTTPS" \
                "back" "Go Back to the previous questionnaire section") || return 10
            case "$dns_action" in
                retry) continue ;;
                without_ssl)
                    unset 'SELECTED[SSL]'
                    EXTERNAL_SCHEME="http"
                    break
                    ;;
                back) return 10 ;;
            esac
        done
    else
        EXTERNAL_SCHEME="http"
    fi
    return 0
}

collect_security() {
    CURRENT_SSH_PORTS=$(detect_ssh_ports)
    SSH_NEW_PORT="${CURRENT_SSH_PORTS%%,*}"
    SSH_ADMIN_USER=""
    SSH_ADMIN_PUBLIC_KEY=""
    SSH_PASSWORD_AUTH="yes"
    SSH_ROOT_LOGIN="prohibit-password"
    SSH_ADMIN_PASSWORD=""
    UFW_EXTRA_PORTS=""

    if selected SSH_HARDEN; then
        while true; do
            SSH_ADMIN_USER=$(ui_input "SSH/sudo administrator user:" "${SSH_ADMIN_USER:-admin}") || return 10
            if ! validate_unix_user "$SSH_ADMIN_USER"; then
                ui_invalid "Invalid administrator username. Use a valid Linux username."
                continue
            fi
            if [[ $SSH_ADMIN_USER == "root" ]]; then
                ui_invalid "Choose a separate administrator account, not root."
                continue
            fi
            break
        done
        while true; do
            SSH_NEW_PORT=$(ui_input "New SSH port. The current port remains active until manual finalization:" "$SSH_NEW_PORT") || return 10
            if ! validate_port "$SSH_NEW_PORT"; then
                ui_invalid "Invalid SSH port. Enter a number from 1 to 65535."
                continue
            fi
            local reason
            reason=$(port_conflict_reason "$SSH_NEW_PORT" "ssh" || true)
            if [[ -n $reason ]]; then
                ui_invalid "SSH port $SSH_NEW_PORT conflicts with $reason. Enter another port."
                continue
            fi
            break
        done

        local auth_mode
        auth_mode=$(ui_menu "Administrator authentication method:" \
            "key" "Provided SSH public key only — recommended" \
            "key_password" "SSH key and random emergency password" \
            "password" "Random password without providing a key") || return 10
        case "$auth_mode" in
            key)
                SSH_PASSWORD_AUTH="no"
                while true; do
                    SSH_ADMIN_PUBLIC_KEY=$(ui_input "Paste the complete administrator public key (ssh-ed25519 ...):" "") || return 10
                    [[ $SSH_ADMIN_PUBLIC_KEY =~ ^(ssh-ed25519|sk-ssh-ed25519@openssh.com|ecdsa-sha2-nistp256|ssh-rsa)[[:space:]] ]] && break
                    ui_invalid "Invalid SSH public key. Paste the complete single-line public key beginning with ssh-ed25519, ecdsa-sha2-nistp256, sk-ssh-ed25519@openssh.com, or ssh-rsa."
                done
                ;;
            key_password)
                SSH_PASSWORD_AUTH="yes"
                while true; do
                    SSH_ADMIN_PUBLIC_KEY=$(ui_input "Paste the complete administrator public key:" "") || return 10
                    [[ $SSH_ADMIN_PUBLIC_KEY =~ ^(ssh-ed25519|sk-ssh-ed25519@openssh.com|ecdsa-sha2-nistp256|ssh-rsa)[[:space:]] ]] && break
                    ui_invalid "Invalid SSH public key. Paste the complete single-line public key."
                done
                SSH_ADMIN_PASSWORD=$(random_secret 28)
                ;;
            password)
                SSH_PASSWORD_AUTH="yes"
                SSH_ADMIN_PASSWORD=$(random_secret 28)
                ;;
        esac

        local decision
        decision=$(ui_decision "Disable root SSH login completely?" yes) || return 10
        [[ $decision == "yes" ]] && SSH_ROOT_LOGIN="no" || SSH_ROOT_LOGIN="prohibit-password"
    fi

    if selected UFW; then
        while true; do
            UFW_EXTRA_PORTS=$(ui_input "Additional public TCP ports for UFW, separated by commas; leave empty if none:" "${UFW_EXTRA_PORTS:-}") || return 10
            UFW_EXTRA_PORTS=${UFW_EXTRA_PORTS// /}
            local invalid_port="" port
            if [[ -n $UFW_EXTRA_PORTS ]]; then
                IFS=',' read -r -a _ports <<<"$UFW_EXTRA_PORTS"
                for port in "${_ports[@]}"; do
                    if ! validate_port "$port"; then invalid_port=$port; break; fi
                done
            fi
            [[ -z $invalid_port ]] && break
            ui_invalid "Invalid additional TCP port: $invalid_port. Enter comma-separated numbers from 1 to 65535."
        done
    fi
    return 0
}

collect_cron_and_backups() {
    CRON_EXPRESSION=""
    CRON_COMMAND=""
    BACKUP_SCHEDULE="daily"
    BACKUP_TIME="03:30"
    BACKUP_RETENTION_DAYS=14
    BACKUP_INCLUDE_FILES=1

    if selected CRON; then
        if [[ $APP_TYPE == "laravel" ]]; then
            CRON_EXPRESSION="* * * * *"
            CRON_COMMAND="cd $APP_PATH && $PHP_BIN artisan schedule:run"
        else
            while true; do
                CRON_EXPRESSION=$(ui_input "Cron expression (5 fields), for example 0 3 * * *:" "${CRON_EXPRESSION:-0 3 * * *}") || return 10
                [[ $(awk '{print NF}' <<<"$CRON_EXPRESSION") -eq 5 ]] && break
                ui_invalid "The cron expression must contain exactly 5 fields. Example: 0 3 * * *"
            done
            while true; do
                CRON_COMMAND=$(ui_input "Cron command executed as $DEPLOY_USER:" "${CRON_COMMAND:-}") || return 10
                [[ -n ${CRON_COMMAND//[[:space:]]/} ]] && break
                ui_invalid "The cron command is required."
            done
        fi
    fi

    if selected BACKUPS; then
        BACKUP_SCHEDULE=$(ui_menu "Backup frequency:" \
            "daily" "Daily" \
            "weekly" "Weekly on Sunday") || return 10
        while true; do
            BACKUP_TIME=$(ui_input "Backup time HH:MM:" "${BACKUP_TIME:-03:30}") || return 10
            validate_hhmm "$BACKUP_TIME" && break
            ui_invalid "Invalid backup time. Use 24-hour HH:MM format, for example 03:30."
        done
        while true; do
            BACKUP_RETENTION_DAYS=$(ui_input "Backup retention in days:" "${BACKUP_RETENTION_DAYS:-14}") || return 10
            [[ $BACKUP_RETENTION_DAYS =~ ^[1-9][0-9]{0,3}$ ]] && break
            ui_invalid "Invalid retention period. Enter a positive number from 1 to 9999 days."
        done
        local decision
        decision=$(ui_decision "Should the backup include application files (excluding vendor, node_modules, and logs)?" yes) || return 10
        [[ $decision == "yes" ]] && BACKUP_INCLUDE_FILES=1 || BACKUP_INCLUDE_FILES=0
    fi
    return 0
}

summary_text() {
    local components=""
    local key
    for key in WEB DATABASE PHP NODE PNPM COMPOSER REDIS REVERB GIT GIT_SSH_KEY SSL UFW FAIL2BAN SSH_HARDEN CRON QUEUE BACKUPS; do
        selected "$key" && components+="$key "
    done
    cat <<EOF
Project:                 $PROJECT_NAME ($PROJECT_SLUG)
Application type:        $APP_TYPE
Components:              $components
Deployment user:         $DEPLOY_USER
Directory:               $APP_PATH
Web root:                ${WEB_ROOT_PATH:-automatic detection after checkout}
Network topology:        ${NETWORK_MODE:-direct}
Domain:                  ${DOMAIN:-none; IP only}
Aliases:                 ${DOMAIN_ALIASES:-none}
External protocol:       ${EXTERNAL_SCHEME:-http}
Public DNS IP:           ${PUBLIC_IP:-not required}
Reverse proxy IP:        ${REVERSE_PROXY_IP:-none}
Local bind address:      $BIND_IP
Local IPv6:              ${LOCAL_IPV6S:-none}
Web server:              $WEB_SERVER
Database:                $DB_ENGINE ${DB_NAME:+($DB_NAME / $DB_USER)}
PHP:                     ${PHP_VERSION:-not selected} ${PHP_UPSTREAM_LATEST:+(upstream latest: $PHP_UPSTREAM_LATEST)}
Node.js:                 ${NODE_VERSION:-not selected} ${NODE_RECOMMENDED:+(recommended LTS: $NODE_RECOMMENDED; Current: $NODE_LATEST)}
pnpm:                    $(selected PNPM && echo yes || echo no)
Redis:                   $(selected REDIS && echo yes || echo no)
Reverb:                  ${REVERB_DOMAIN:-no}
Git:                     ${GIT_REPO:-no} $(selected GIT && printf '(branch: %s; mode: %s)' "$GIT_BRANCH" "$GIT_DEPLOY_TRIGGER" || true)
SSH deployment key:      $(selected GIT_SSH_KEY && echo yes || echo no)
Process manager:         $PROCESS_MANAGER
Local HTTPS certificate: $(selected SSL && echo yes || echo no)
Current/new SSH port:    $CURRENT_SSH_PORTS / $SSH_NEW_PORT
Backup:                  $(selected BACKUPS && echo "$BACKUP_SCHEDULE $BACKUP_TIME, retention $BACKUP_RETENTION_DAYS days" || echo no)
EOF
}

save_answers() {
    RUN_DIR="$STATE_ROOT/$PROJECT_SLUG"
    mkdir -p "$RUN_DIR"
    chmod 700 "$RUN_DIR"
    ANSWERS_FILE="$RUN_DIR/answers.env"
    {
        printf '# QuickDeploy %s — configuration generated %s\n' "$SCRIPT_VERSION" "$(date -Is)"
        printf 'CONFIG_SCHEMA_VERSION=%q\n' "$CONFIG_SCHEMA_VERSION"
        local name
        for name in PROJECT_SLUG PROJECT_NAME APP_TYPE DEPLOY_USER APP_PATH WEB_ROOT_PATH NETWORK_MODE EXTERNAL_SCHEME REVERSE_PROXY_IP DOMAIN_MODE DOMAIN DOMAIN_ALIASES PUBLIC_IP BIND_IP LOCAL_IPV6S WEB_SERVER DB_ENGINE DB_NAME DB_USER DB_PASSWORD PHP_VERSION PHP_BIN PHP_FPM_SOCKET PHP_UPSTREAM_LATEST NODE_VERSION NODE_PREFIX NODE_BIN NPM_BIN NODE_RECOMMENDED NODE_LATEST GIT_REPO GIT_BRANCH GIT_PROVIDER GIT_HOST GIT_SSH_USER GIT_SSH_PORT GIT_KEY_PATH GIT_CLONE_NOW GIT_RUN_MIGRATIONS GIT_RUN_BUILD GIT_DEPLOY_TRIGGER GIT_POLL_MINUTES GIT_SSH_PASSPHRASE PROCESS_MANAGER NODE_PORT NODE_START_COMMAND QUEUE_WORKERS QUEUE_NAMES QUEUE_TRIES QUEUE_TIMEOUT REVERB_DOMAIN REVERB_PORT REVERB_APP_ID REVERB_APP_KEY REVERB_APP_SECRET SSL_EMAIL CURRENT_SSH_PORTS SSH_NEW_PORT SSH_ADMIN_USER SSH_ADMIN_PUBLIC_KEY SSH_PASSWORD_AUTH SSH_ROOT_LOGIN SSH_ADMIN_PASSWORD UFW_EXTRA_PORTS CRON_EXPRESSION CRON_COMMAND BACKUP_SCHEDULE BACKUP_TIME BACKUP_RETENTION_DAYS BACKUP_INCLUDE_FILES; do
            printf '%s=%q\n' "$name" "${!name:-}"
        done
        for name in "${!SELECTED[@]}"; do
            printf 'SELECTED_%s=1\n' "$name"
        done
    } >"$ANSWERS_FILE"
    chmod 600 "$ANSWERS_FILE"
}

saved_config_files() {
    find "$STATE_ROOT" -mindepth 2 -maxdepth 2 -type f -name answers.env -print 2>/dev/null | sort
}

choose_saved_config() {
    local -a files=() menu_items=()
    local file slug modified choice index
    mapfile -t files < <(saved_config_files)
    ((${#files[@]} > 0)) || return 1

    for file in "${files[@]}"; do
        slug=$(basename "$(dirname "$file")")
        modified=$(date -r "$file" '+%F %H:%M' 2>/dev/null || printf 'unknown date')
        menu_items+=("$slug" "Saved $modified")
    done

    choice=$(ui_menu "Select a saved QuickDeploy configuration:" "${menu_items[@]}") || return 10
    for index in "${!files[@]}"; do
        if [[ $(basename "$(dirname "${files[$index]}")") == "$choice" ]]; then
            printf '%s' "${files[$index]}"
            return 0
        fi
    done
    return 1
}

load_saved_answers() {
    local file=$1 key component
    [[ -f $file ]] || die "Saved configuration does not exist: $file"
    [[ $(stat -c '%U' "$file") == root ]] || die "Saved configuration must be owned by root: $file"

    declare -gA SELECTED=()
    # The file is generated by QuickDeploy, owned by root, and stored with mode 600.
    # shellcheck disable=SC1090
    source "$file"

    while IFS= read -r key; do
        component=${key#SELECTED_}
        if [[ ${!key:-0} == 1 ]]; then
            SELECTED[$component]=1
        fi
        unset "$key"
    done < <(grep -oE '^SELECTED_[A-Z0-9_]+' "$file" 2>/dev/null || true)

    if ! validate_slug "${PROJECT_SLUG:-}"; then
        warn "Saved configuration has an invalid project identifier: $file"
        return 1
    fi
    if [[ ! ${APP_PATH:-} =~ ^/[A-Za-z0-9._/-]+$ || $APP_PATH == "/" ]]; then
        warn "Saved configuration has an invalid application directory: $file"
        return 1
    fi
    if ! validate_unix_user "${DEPLOY_USER:-}"; then
        warn "Saved configuration has an invalid deployment user: $file"
        return 1
    fi

    WEB_ROOT_PATH=${WEB_ROOT_PATH:-}
    NETWORK_MODE=${NETWORK_MODE:-direct}
    EXTERNAL_SCHEME=${EXTERNAL_SCHEME:-http}
    REVERSE_PROXY_IP=${REVERSE_PROXY_IP:-}
    PUBLIC_IP=${PUBLIC_IP:-}
    GIT_SSH_PASSPHRASE=${GIT_SSH_PASSPHRASE:-}
    PHP_BIN=${PHP_BIN:-}
    PHP_FPM_SOCKET=${PHP_FPM_SOCKET:-}
    NODE_PREFIX=${NODE_PREFIX:-}
    NODE_BIN=${NODE_BIN:-}
    NPM_BIN=${NPM_BIN:-}

    if [[ -n ${PHP_VERSION:-} ]]; then
        PHP_BIN=${PHP_BIN:-/usr/bin/php${PHP_VERSION}}
        PHP_FPM_SOCKET=${PHP_FPM_SOCKET:-/run/php/php${PHP_VERSION}-fpm.sock}
    fi
    if [[ -n ${NODE_VERSION:-} && -z $NODE_PREFIX ]]; then
        local node_arch
        case "$(uname -m)" in
            x86_64) node_arch="x64" ;;
            aarch64|arm64) node_arch="arm64" ;;
            *) die "Unsupported architecture for the saved Node.js configuration: $(uname -m)" ;;
        esac
        NODE_PREFIX="/opt/nodejs/node-v${NODE_VERSION}-linux-${node_arch}"
        NODE_BIN="$NODE_PREFIX/bin/node"
        NPM_BIN="$NODE_PREFIX/bin/npm"
    fi

    RUN_DIR=$(dirname "$file")
    ANSWERS_FILE=$file
    log "Loaded saved configuration: $file"
}

prepare_configuration() {
    local -a configs=()
    local mode saved summary action
    mapfile -t configs < <(saved_config_files)

    if ((${#configs[@]} > 0)); then
        mode=$(ui_menu "Saved QuickDeploy configurations were found. What should the installer do?" \
            "load" "Load a saved configuration" \
            "new" "Start a new configuration") || mode="new"
        if [[ $mode == "load" ]]; then
            saved=$(choose_saved_config) || saved=""
            if [[ -n $saved ]]; then
                if ! load_saved_answers "$saved"; then
                    ui_invalid "The selected saved configuration is invalid or incomplete:

$saved

Choose another saved configuration or start a new questionnaire."
                    prepare_configuration
                    return
                fi
                summary=$(summary_text)
                ui_textbox_content "Loaded configuration" "$summary"
                action=$(ui_menu "What should be done with this saved configuration?" \
                    "install" "Use it and start installation" \
                    "new" "Start a new questionnaire" \
                    "back" "Choose another saved configuration") || action="new"
                [[ $action == "install" ]] && return 0
                if [[ $action == "back" ]]; then
                    prepare_configuration
                    return
                fi
            fi
        fi
    fi

    GIT_REPO=""
    WEB_ROOT_PATH=""
    collect_all
}

collect_all() {
    local -a stages=(
        collect_components
        collect_project
        collect_network_and_domain
        collect_web
        collect_database
        collect_php
        collect_node
        collect_git
        collect_runtime
        collect_ssl
        collect_security
        collect_cron_and_backups
    )
    local -a labels=(
        "Components"
        "Project"
        "Network and domain"
        "Web server"
        "Database"
        "PHP"
        "Node.js"
        "Git deployment"
        "Runtime processes"
        "HTTPS"
        "Security"
        "Cron and backups"
    )
    local stage=0 rc action summary

    while ((stage < ${#stages[@]})); do
        log "Questionnaire section $((stage + 1))/${#stages[@]}: ${labels[$stage]}"
        if "${stages[$stage]}"; then
            stage=$((stage + 1))
        else
            rc=$?
            if ((rc == 10)); then
                if ((stage > 0)); then
                    stage=$((stage - 1))
                else
                    if ui_yesno "You are at the first section. Exit QuickDeploy?" no; then
                        exit 0
                    fi
                fi
            else
                return "$rc"
            fi
        fi
    done

    while true; do
        summary=$(summary_text)
        ui_textbox_content "Pre-installation summary" "$summary"
        action=$(ui_menu "All required data has been collected. What should QuickDeploy do?" \
            "install" "Save the answers and start installation" \
            "back" "Return to the previous questionnaire section") || action="back"
        if [[ $action == "install" ]]; then
            save_answers
            return 0
        fi
        stage=$((${#stages[@]} - 1))
        while ((stage < ${#stages[@]})); do
            if "${stages[$stage]}"; then
                stage=$((stage + 1))
            else
                rc=$?
                if ((rc == 10)); then
                    if ((stage > 0)); then stage=$((stage - 1)); fi
                else
                    return "$rc"
                fi
            fi
        done
    done
}

install_base_packages() {
    log "Installing base packages..."
    apt_install software-properties-common openssh-client openssh-server sudo zstd
}

ensure_deploy_user() {
    if ! id "$DEPLOY_USER" >/dev/null 2>&1; then
        log "Creating deployment user $DEPLOY_USER..."
        adduser --disabled-password --gecos "" "$DEPLOY_USER" >>"$LOG_FILE" 2>&1
    fi
    usermod -aG www-data "$DEPLOY_USER"
    install -d -m 755 "$(dirname "$APP_PATH")"
    install -d -o "$DEPLOY_USER" -g www-data -m 2750 "$APP_PATH"
}

check_service_conflicts() {
    if selected WEB; then
        local desired_service=""
        case "$WEB_SERVER" in
            nginx) desired_service="nginx" ;;
            apache) desired_service="apache2" ;;
            caddy) desired_service="caddy" ;;
        esac
        local service
        for service in nginx apache2 caddy; do
            if [[ $service != "$desired_service" ]] && systemctl is-active --quiet "$service" 2>/dev/null; then
                die "Service $service is already running and may occupy ports 80/443. Stop it or select it as the web server."
            fi
        done
    fi
    if [[ $DB_ENGINE == "mysql" ]] && dpkg-query -W -f='${Status}' mariadb-server 2>/dev/null | grep -Fq 'install ok installed'; then
        die "MariaDB is already installed; automatically replacing it with MySQL is unsafe."
    fi
    if [[ $DB_ENGINE == "mariadb" ]] && dpkg-query -W -f='${Status}' mysql-server 2>/dev/null | grep -Fq 'install ok installed'; then
        die "MySQL is already installed; automatically replacing it with MariaDB is unsafe."
    fi
}

install_web_server() {
    case "$WEB_SERVER" in
        nginx)
            log "Installing Nginx..."
            apt_install nginx
            systemctl enable --now nginx >>"$LOG_FILE" 2>&1
            ;;
        apache)
            log "Installing Apache..."
            apt_install apache2
            a2enmod rewrite headers proxy proxy_http proxy_wstunnel proxy_fcgi setenvif ssl http2 >>"$LOG_FILE" 2>&1
            systemctl enable --now apache2 >>"$LOG_FILE" 2>&1
            ;;
        caddy)
            log "Installing Caddy from the Ubuntu repository..."
            apt_install caddy
            usermod -aG www-data caddy || true
            systemctl enable caddy >>"$LOG_FILE" 2>&1
            ;;
        none) ;;
    esac
}

available_package() {
    apt-cache show "$1" >/dev/null 2>&1
}

install_php() {
    selected PHP || return 0
    log "Installing PHP $PHP_VERSION and extensions..."
    available_package "php${PHP_VERSION}-cli" || die "Required package php${PHP_VERSION}-cli is unavailable."
    available_package "php${PHP_VERSION}-fpm" || die "Required package php${PHP_VERSION}-fpm is unavailable."
    local -a candidates=(
        "php${PHP_VERSION}-cli" "php${PHP_VERSION}-fpm" "php${PHP_VERSION}-common"
        "php${PHP_VERSION}-curl" "php${PHP_VERSION}-mbstring" "php${PHP_VERSION}-xml"
        "php${PHP_VERSION}-zip" "php${PHP_VERSION}-bcmath" "php${PHP_VERSION}-intl"
        "php${PHP_VERSION}-gd" "php${PHP_VERSION}-opcache" "php${PHP_VERSION}-readline"
    )
    case "$DB_ENGINE" in
        mysql|mariadb) candidates+=("php${PHP_VERSION}-mysql") ;;
        postgresql) candidates+=("php${PHP_VERSION}-pgsql") ;;
    esac
    selected REDIS && candidates+=("php${PHP_VERSION}-redis")
    local -a packages=()
    local pkg
    for pkg in "${candidates[@]}"; do
        if available_package "$pkg"; then
            packages+=("$pkg")
        else
            warn "Package $pkg is unavailable and will be skipped."
        fi
    done
    ((${#packages[@]} > 0)) || die "No PHP packages are available for installation."
    apt_install "${packages[@]}"
    [[ -x $PHP_BIN ]] || die "$PHP_BIN was not found after installation."
    systemctl enable --now "php${PHP_VERSION}-fpm" >>"$LOG_FILE" 2>&1

    local ini="/etc/php/${PHP_VERSION}/fpm/conf.d/99-quickdeploy.ini"
    cat >"$ini" <<EOF
expose_php = Off
cgi.fix_pathinfo = 0
memory_limit = 512M
upload_max_filesize = 64M
post_max_size = 64M
max_execution_time = 60
opcache.enable = 1
opcache.enable_cli = 1
opcache.validate_timestamps = 1
session.cookie_httponly = 1
session.cookie_samesite = Lax
EOF
    systemctl restart "php${PHP_VERSION}-fpm"
}

install_composer() {
    selected COMPOSER || return 0
    log "Installing Composer with installer signature verification..."
    local temp_dir expected actual
    temp_dir=$(mktemp -d)
    curl -fsSL https://getcomposer.org/installer -o "$temp_dir/composer-setup.php"
    expected=$(curl -fsSL https://composer.github.io/installer.sig)
    actual=$($PHP_BIN -r "echo hash_file('sha384', '$temp_dir/composer-setup.php');")
    [[ $expected == "$actual" ]] || die "The Composer installer signature is invalid."
    "$PHP_BIN" "$temp_dir/composer-setup.php" --quiet --install-dir=/usr/local/bin --filename=composer
    rm -rf "$temp_dir"
    chmod 755 /usr/local/bin/composer
}

install_node() {
    selected NODE || return 0
    log "Installing Node.js $NODE_VERSION from the official nodejs.org distribution..."
    local node_arch archive base temp_dir expected actual
    case "$(uname -m)" in
        x86_64) node_arch="x64" ;;
        aarch64|arm64) node_arch="arm64" ;;
        *) die "Unsupported Node.js architecture." ;;
    esac
    archive="node-v${NODE_VERSION}-linux-${node_arch}.tar.xz"
    base="https://nodejs.org/dist/v${NODE_VERSION}"
    temp_dir=$(mktemp -d)
    curl -fsSL "$base/$archive" -o "$temp_dir/$archive"
    curl -fsSL "$base/SHASUMS256.txt" -o "$temp_dir/SHASUMS256.txt"
    expected=$(awk -v f="$archive" '$2==f {print $1}' "$temp_dir/SHASUMS256.txt")
    actual=$(sha256sum "$temp_dir/$archive" | awk '{print $1}')
    [[ -n $expected && $expected == "$actual" ]] || die "The Node.js checksum is invalid."
    install -d -m 755 /opt/nodejs
    rm -rf "$NODE_PREFIX"
    tar -xJf "$temp_dir/$archive" -C /opt/nodejs
    rm -rf "$temp_dir"
    ln -sfn "$NODE_BIN" /usr/local/bin/node
    ln -sfn "$NPM_BIN" /usr/local/bin/npm
    ln -sfn "$NODE_PREFIX/bin/npx" /usr/local/bin/npx
    [[ -x $NODE_BIN ]] || die "Node.js installation failed."
}

install_pnpm() {
    selected PNPM || return 0
    log "Installing the latest pnpm using npm..."
    "$NPM_BIN" install --global pnpm@latest --prefix "$NODE_PREFIX" >>"$LOG_FILE" 2>&1
    [[ -x "$NODE_PREFIX/bin/pnpm" ]] || die "pnpm installation failed."
    ln -sfn "$NODE_PREFIX/bin/pnpm" /usr/local/bin/pnpm
    [[ -x "$NODE_PREFIX/bin/pnpx" ]] && ln -sfn "$NODE_PREFIX/bin/pnpx" /usr/local/bin/pnpx || true
}

install_database() {
    case "$DB_ENGINE" in
        mariadb)
            log "Installing and configuring MariaDB..."
            apt_install mariadb-server mariadb-client
            systemctl enable --now mariadb >>"$LOG_FILE" 2>&1
            cat >/etc/mysql/mariadb.conf.d/99-quickdeploy.cnf <<'EOF'
[mysqld]
bind-address = 127.0.0.1
skip-name-resolve
EOF
            systemctl restart mariadb
            mysql <<SQL
CREATE DATABASE IF NOT EXISTS \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '$DB_USER'@'localhost' IDENTIFIED BY '$DB_PASSWORD';
ALTER USER '$DB_USER'@'localhost' IDENTIFIED BY '$DB_PASSWORD';
CREATE USER IF NOT EXISTS '$DB_USER'@'127.0.0.1' IDENTIFIED BY '$DB_PASSWORD';
ALTER USER '$DB_USER'@'127.0.0.1' IDENTIFIED BY '$DB_PASSWORD';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'localhost';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'127.0.0.1';
FLUSH PRIVILEGES;
SQL
            ;;
        mysql)
            log "Installing and configuring MySQL..."
            apt_install mysql-server mysql-client
            systemctl enable --now mysql >>"$LOG_FILE" 2>&1
            cat >/etc/mysql/mysql.conf.d/99-quickdeploy.cnf <<'EOF'
[mysqld]
bind-address = 127.0.0.1
mysqlx-bind-address = 127.0.0.1
EOF
            systemctl restart mysql
            mysql <<SQL
CREATE DATABASE IF NOT EXISTS \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '$DB_USER'@'localhost' IDENTIFIED WITH caching_sha2_password BY '$DB_PASSWORD';
ALTER USER '$DB_USER'@'localhost' IDENTIFIED WITH caching_sha2_password BY '$DB_PASSWORD';
CREATE USER IF NOT EXISTS '$DB_USER'@'127.0.0.1' IDENTIFIED WITH caching_sha2_password BY '$DB_PASSWORD';
ALTER USER '$DB_USER'@'127.0.0.1' IDENTIFIED WITH caching_sha2_password BY '$DB_PASSWORD';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'localhost';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'127.0.0.1';
FLUSH PRIVILEGES;
SQL
            ;;
        postgresql)
            log "Installing and configuring PostgreSQL..."
            apt_install postgresql postgresql-client
            systemctl enable --now postgresql >>"$LOG_FILE" 2>&1
            sudo -u postgres -H psql -v ON_ERROR_STOP=1 -c "ALTER SYSTEM SET listen_addresses = 'localhost';" >>"$LOG_FILE" 2>&1
            systemctl restart postgresql
            sudo -u postgres -H psql -v ON_ERROR_STOP=1 --set=db_user="$DB_USER" --set=db_password="$DB_PASSWORD" --set=db_name="$DB_NAME" <<'SQL'
SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', :'db_user', :'db_password')
WHERE NOT EXISTS (SELECT FROM pg_catalog.pg_roles WHERE rolname = :'db_user')
\gexec
SELECT format('ALTER ROLE %I WITH LOGIN PASSWORD %L', :'db_user', :'db_password')
\gexec
SELECT format('CREATE DATABASE %I OWNER %I ENCODING %L', :'db_name', :'db_user', 'UTF8')
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'db_name')
\gexec
SQL
            ;;
        none) ;;
    esac
}

install_redis() {
    selected REDIS || return 0
    log "Installing Redis..."
    apt_install redis-server redis-tools
    local conf=/etc/redis/redis.conf
    if [[ -f $conf ]]; then
        sed -ri 's/^#?\s*supervised\s+.*/supervised systemd/' "$conf"
        sed -ri 's/^#?\s*bind\s+.*/bind 127.0.0.1 ::1/' "$conf"
        sed -ri 's/^#?\s*protected-mode\s+.*/protected-mode yes/' "$conf"
    fi
    systemctl enable --now redis-server >>"$LOG_FILE" 2>&1
    systemctl restart redis-server
}

setup_git_ssh_key() {
    selected GIT_SSH_KEY || return 0
    log "Preparing a dedicated SSH key for the Git repository..."
    install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 700 "/home/$DEPLOY_USER/.ssh"
    if [[ ! -f $GIT_KEY_PATH ]]; then
        sudo -u "$DEPLOY_USER" -H ssh-keygen -t ed25519 -a 64 -N "$GIT_SSH_PASSPHRASE" -C "quickdeploy:$PROJECT_SLUG@$(hostname -f 2>/dev/null || hostname)" -f "$GIT_KEY_PATH" >>"$LOG_FILE" 2>&1
    fi
    chmod 600 "$GIT_KEY_PATH"
    chmod 644 "$GIT_KEY_PATH.pub"
    chown "$DEPLOY_USER:$DEPLOY_USER" "$GIT_KEY_PATH" "$GIT_KEY_PATH.pub"

    local known_hosts="/home/$DEPLOY_USER/.ssh/known_hosts"
    touch "$known_hosts"
    chown "$DEPLOY_USER:$DEPLOY_USER" "$known_hosts"
    chmod 600 "$known_hosts"
    local known_host_lookup="$GIT_HOST"
    [[ $GIT_SSH_PORT != "22" ]] && known_host_lookup="[$GIT_HOST]:$GIT_SSH_PORT"
    if ! ssh-keygen -F "$known_host_lookup" -f "$known_hosts" >/dev/null 2>&1; then
        if [[ $GIT_PROVIDER == "bitbucket" && $GIT_HOST == "bitbucket.org" && $GIT_SSH_PORT == "22" ]]; then
            curl -fsSL https://bitbucket.org/site/ssh >>"$known_hosts" || die "Failed to download the official Bitbucket host keys."
        else
            ssh-keyscan -p "$GIT_SSH_PORT" -H "$GIT_HOST" >>"$known_hosts" 2>>"$LOG_FILE" || die "Failed to retrieve the host key for $GIT_HOST:$GIT_SSH_PORT."
        fi
    fi

    local provider_path=""
    case "$GIT_PROVIDER" in
        bitbucket) provider_path="Bitbucket: Repository settings -> Access keys -> Add key" ;;
        github) provider_path="GitHub: Repository Settings -> Deploy keys -> Add deploy key" ;;
        gitlab) provider_path="GitLab: Settings -> Repository -> Deploy keys" ;;
        custom) provider_path="Add the public key in the Git server control panel or authorized_keys" ;;
    esac

    local test_output test_code=0 batch_opt="" action
    [[ -z $GIT_SSH_PASSPHRASE ]] && batch_opt="-o BatchMode=yes"
    while true; do
        clear || true
        printf '\n============================================================\n'
        printf 'PUBLIC DEPLOYMENT KEY FOR %s\n' "$GIT_PROVIDER"
        printf '%s\n' "$provider_path"
        printf 'Add it as a read-only repository access key.\n'
        printf '============================================================\n'
        cat "$GIT_KEY_PATH.pub"
        printf '\n============================================================\n'
        read -r -p "After adding or correcting the key in the provider control panel, press Enter to test the connection... " _

        set +e
        test_output=$(sudo -u "$DEPLOY_USER" -H env HOME="/home/$DEPLOY_USER" GIT_SSH_COMMAND="ssh -p $GIT_SSH_PORT -i $GIT_KEY_PATH -o IdentitiesOnly=yes -o UserKnownHostsFile=$known_hosts" \
            ssh -T -p "$GIT_SSH_PORT" -i "$GIT_KEY_PATH" $batch_opt -o IdentitiesOnly=yes -o UserKnownHostsFile="$known_hosts" "$GIT_SSH_USER@$GIT_HOST" 2>&1)
        test_code=$?
        set -e
        printf '%s\n' "$test_output" | tee -a "$LOG_FILE" >&3

        if ((test_code == 0)) || grep -Eqi 'authenticated|successfully authenticated|shell access is disabled|welcome to gitlab' <<<"$test_output"; then
            log "SSH authentication to $GIT_HOST was confirmed."
            return 0
        fi

        action=$(ui_menu "The Git SSH key was not accepted.\n\nHost: $GIT_SSH_USER@$GIT_HOST:$GIT_SSH_PORT\nExit code: $test_code\n\n$test_output\n\nWhat should the installer do?" \
            "retry" "Test the same key again after correcting provider settings" \
            "continue" "Continue anyway and let the clone step verify access" \
            "abort" "Stop installation") || action="abort"
        case "$action" in
            retry) continue ;;
            continue)
                warn "Continuing despite a failed SSH authentication test."
                return 0
                ;;
            abort) die "Git SSH authentication was not confirmed." ;;
        esac
    done
}

clone_repository() {
    selected GIT || return 0
    ((GIT_CLONE_NOW == 1)) || return 0

    local known_hosts="/home/$DEPLOY_USER/.ssh/known_hosts"
    local -a env_args=()
    local clone_output clone_code action repository_folder

    while true; do
        log "Cloning repository $GIT_REPO, branch $GIT_BRANCH..."
        if [[ -d "$APP_PATH/.git" ]]; then
            warn "A repository already exists in $APP_PATH; cloning was skipped."
            return 0
        fi
        if [[ -n $(find "$APP_PATH" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; then
            action=$(ui_menu "The target directory is not empty and is not a Git repository:\n\n$APP_PATH\n\nWhat should the installer do?" \
                "retry" "Retry after you empty or move the directory" \
                "skip" "Continue without cloning" \
                "abort" "Stop installation") || action="abort"
            case "$action" in
                retry) continue ;;
                skip) warn "Repository cloning was skipped by the user."; GIT_CLONE_NOW=0; return 0 ;;
                abort) die "Git clone was cancelled because the target directory is not empty." ;;
            esac
        fi

        env_args=()
        if selected GIT_SSH_KEY; then
            env_args+=("GIT_SSH_COMMAND=ssh -p $GIT_SSH_PORT -i $GIT_KEY_PATH -o IdentitiesOnly=yes -o UserKnownHostsFile=$known_hosts")
        fi
        set +e
        clone_output=$(sudo -u "$DEPLOY_USER" -H env HOME="/home/$DEPLOY_USER" "${env_args[@]}" \
            git clone --branch "$GIT_BRANCH" --single-branch -- "$GIT_REPO" "$APP_PATH" 2>&1)
        clone_code=$?
        set -e
        printf '%s\n' "$clone_output" >>"$LOG_FILE"
        if ((clone_code == 0)); then
            return 0
        fi

        rm -rf -- "$APP_PATH"
        install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 750 "$APP_PATH"
        action=$(ui_menu "Git clone failed.\n\nRepository: $GIT_REPO\nBranch: $GIT_BRANCH\nExit code: $clone_code\n\n$clone_output\n\nWhat should the installer do?" \
            "retry" "Retry with the same repository and branch" \
            "edit" "Enter the repository URL and branch again" \
            "skip" "Continue without cloning" \
            "abort" "Stop installation") || action="abort"
        case "$action" in
            retry) continue ;;
            edit)
                while true; do
                    GIT_REPO=$(ui_input "Git repository URL:" "$GIT_REPO") || continue
                    if [[ -z $GIT_REPO ]]; then
                        ui_invalid "The repository URL is required."
                        continue
                    fi
                    if selected GIT_SSH_KEY && [[ -z $(extract_git_host "$GIT_REPO") ]]; then
                        ui_invalid "An SSH deployment key is enabled. Enter an SSH URL such as git@bitbucket.org:owner/repository.git."
                        continue
                    fi
                    break
                done
                while true; do
                    GIT_BRANCH=$(ui_input "Deployment branch:" "$GIT_BRANCH") || continue
                    if [[ $GIT_BRANCH =~ ^[A-Za-z0-9._/-]+$ && $GIT_BRANCH != -* ]]; then break; fi
                    ui_invalid "Invalid branch name."
                done
                repository_folder=$(git_repository_name "$GIT_REPO")
                APP_PATH="/var/www/$repository_folder"
                install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 750 "$APP_PATH"
                if selected GIT_SSH_KEY; then
                    GIT_HOST=$(extract_git_host "$GIT_REPO")
                    GIT_SSH_USER=$(extract_git_user "$GIT_REPO")
                    GIT_SSH_PORT=$(extract_git_port "$GIT_REPO")
                    setup_git_ssh_key
                fi
                ;;
            skip)
                warn "Repository cloning was skipped by the user after a clone error."
                GIT_CLONE_NOW=0
                return 0
                ;;
            abort) die "Git clone was cancelled by the user." ;;
        esac
    done
}

ensure_app_skeleton() {
    [[ $APP_TYPE != "none" ]] || return 0
    if [[ ! -e "$APP_PATH/.git" && -z $(find "$APP_PATH" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null) ]]; then
        case "$APP_TYPE" in
            php)
                cat >"$APP_PATH/index.php" <<'PHP'
<?php
declare(strict_types=1);
header('Content-Type: text/plain; charset=utf-8');
echo "QuickDeploy: PHP is working.\n";
PHP
                ;;
            static)
                cat >"$APP_PATH/index.html" <<'HTML'
<!doctype html><html lang="en"><meta charset="utf-8"><title>QuickDeploy</title><h1>QuickDeploy is working</h1></html>
HTML
                ;;
            node)
                cat >"$APP_PATH/package.json" <<'JSON'
{"name":"quickdeploy-node-app","private":true,"scripts":{"start":"node server.js"}}
JSON
                cat >"$APP_PATH/server.js" <<'JS'
const http = require('node:http');
const port = Number(process.env.PORT || 3000);
http.createServer((req, res) => {
  res.writeHead(200, {'content-type': 'text/plain; charset=utf-8'});
  res.end('QuickDeploy: Node.js is working.\n');
}).listen(port, '127.0.0.1');
JS
                ;;
            laravel)
                die "For Laravel, provide a Git repository containing the project. Automatic creation of a new Laravel application is not enabled."
                ;;
        esac
    fi
    chown -R "$DEPLOY_USER:www-data" "$APP_PATH"
}

env_set() {
    local file=$1 key=$2 value=$3 temp escaped line done=0
    escaped=${value//\\/\\\\}
    escaped=${escaped//\"/\\\"}
    escaped=${escaped//\$/\\$}
    temp=$(mktemp)
    while IFS= read -r line || [[ -n $line ]]; do
        if [[ $line == "$key="* ]]; then
            if ((done == 0)); then
                printf '%s="%s"\n' "$key" "$escaped" >>"$temp"
                done=1
            fi
        else
            printf '%s\n' "$line" >>"$temp"
        fi
    done <"$file"
    if ((done == 0)); then
        printf '%s="%s"\n' "$key" "$escaped" >>"$temp"
    fi
    cat "$temp" >"$file"
    rm -f "$temp"
}

configure_application() {
    [[ $APP_TYPE != "none" ]] || return 0
    log "Configuring the application and dependencies..."

    if [[ $APP_TYPE == "laravel" ]]; then
        [[ -f "$APP_PATH/artisan" && -f "$APP_PATH/composer.json" ]] || die "The directory does not appear to contain a Laravel project."
        if [[ ! -f "$APP_PATH/.env" ]]; then
            [[ -f "$APP_PATH/.env.example" ]] && cp "$APP_PATH/.env.example" "$APP_PATH/.env" || touch "$APP_PATH/.env"
        fi
        chown "$DEPLOY_USER:www-data" "$APP_PATH/.env"
        chmod 640 "$APP_PATH/.env"

        sudo -u "$DEPLOY_USER" -H bash -c "cd $(shell_quote "$APP_PATH") && $(shell_quote "$PHP_BIN") /usr/local/bin/composer install --no-dev --prefer-dist --no-interaction --optimize-autoloader" >>"$LOG_FILE" 2>&1

        env_set "$APP_PATH/.env" APP_NAME "$PROJECT_NAME"
        if [[ -n $DOMAIN ]]; then
            env_set "$APP_PATH/.env" APP_URL "${EXTERNAL_SCHEME:-http}://$DOMAIN"
        else
            env_set "$APP_PATH/.env" APP_URL "http://$PUBLIC_IP"
        fi
        env_set "$APP_PATH/.env" APP_ENV "production"
        env_set "$APP_PATH/.env" APP_DEBUG "false"

        if [[ $DB_ENGINE != "none" ]]; then
            local laravel_db_connection="$DB_ENGINE"
            [[ $DB_ENGINE == "mariadb" ]] && laravel_db_connection="mysql"
            [[ $DB_ENGINE == "postgresql" ]] && laravel_db_connection="pgsql"
            env_set "$APP_PATH/.env" DB_CONNECTION "$laravel_db_connection"
            env_set "$APP_PATH/.env" DB_HOST "127.0.0.1"
            env_set "$APP_PATH/.env" DB_PORT "$([[ $DB_ENGINE == postgresql ]] && echo 5432 || echo 3306)"
            env_set "$APP_PATH/.env" DB_DATABASE "$DB_NAME"
            env_set "$APP_PATH/.env" DB_USERNAME "$DB_USER"
            env_set "$APP_PATH/.env" DB_PASSWORD "$DB_PASSWORD"
        fi
        if selected REDIS; then
            env_set "$APP_PATH/.env" REDIS_HOST "127.0.0.1"
            env_set "$APP_PATH/.env" REDIS_PORT "6379"
            selected QUEUE && env_set "$APP_PATH/.env" QUEUE_CONNECTION "redis"
            selected REVERB && env_set "$APP_PATH/.env" BROADCAST_CONNECTION "reverb"
        fi

        if ! grep -qE '^APP_KEY=base64:.+' "$APP_PATH/.env"; then
            sudo -u "$DEPLOY_USER" -H bash -c "cd $(shell_quote "$APP_PATH") && $(shell_quote "$PHP_BIN") artisan key:generate --force" >>"$LOG_FILE" 2>&1
        fi

        if selected REVERB; then
            if ! sudo -u "$DEPLOY_USER" -H bash -c "cd $(shell_quote "$APP_PATH") && $(shell_quote "$PHP_BIN") artisan list --raw | grep -q '^reverb:start'"; then
                sudo -u "$DEPLOY_USER" -H bash -c "cd $(shell_quote "$APP_PATH") && $(shell_quote "$PHP_BIN") /usr/local/bin/composer require laravel/reverb --no-interaction" >>"$LOG_FILE" 2>&1
                sudo -u "$DEPLOY_USER" -H bash -c "cd $(shell_quote "$APP_PATH") && $(shell_quote "$PHP_BIN") artisan reverb:install --no-interaction" >>"$LOG_FILE" 2>&1 || true
            fi
            sudo -u "$DEPLOY_USER" -H bash -c "cd $(shell_quote "$APP_PATH") && $(shell_quote "$PHP_BIN") artisan list --raw | grep -q '^reverb:start'" || die "The reverb:start command is unavailable after package installation."
            env_set "$APP_PATH/.env" REVERB_APP_ID "$REVERB_APP_ID"
            env_set "$APP_PATH/.env" REVERB_APP_KEY "$REVERB_APP_KEY"
            env_set "$APP_PATH/.env" REVERB_APP_SECRET "$REVERB_APP_SECRET"
            env_set "$APP_PATH/.env" REVERB_HOST "$REVERB_DOMAIN"
            if [[ ${EXTERNAL_SCHEME:-http} == "https" ]]; then
                env_set "$APP_PATH/.env" REVERB_PORT "443"
                env_set "$APP_PATH/.env" REVERB_SCHEME "https"
            else
                env_set "$APP_PATH/.env" REVERB_PORT "80"
                env_set "$APP_PATH/.env" REVERB_SCHEME "http"
            fi
            env_set "$APP_PATH/.env" REVERB_SERVER_HOST "127.0.0.1"
            env_set "$APP_PATH/.env" REVERB_SERVER_PORT "$REVERB_PORT"
        fi

        if selected NODE && [[ -f "$APP_PATH/package.json" ]]; then
            if selected PNPM; then
                sudo -u "$DEPLOY_USER" -H env HOME="/home/$DEPLOY_USER" PATH="$NODE_PREFIX/bin:/usr/bin:/bin" bash -c "cd $(shell_quote "$APP_PATH") && pnpm install --frozen-lockfile || pnpm install" >>"$LOG_FILE" 2>&1
                if ((GIT_RUN_BUILD == 1)); then
                    sudo -u "$DEPLOY_USER" -H env HOME="/home/$DEPLOY_USER" PATH="$NODE_PREFIX/bin:/usr/bin:/bin" bash -c "cd $(shell_quote "$APP_PATH") && pnpm run build" >>"$LOG_FILE" 2>&1
                fi
            else
                sudo -u "$DEPLOY_USER" -H env HOME="/home/$DEPLOY_USER" PATH="$NODE_PREFIX/bin:/usr/bin:/bin" bash -c "cd $(shell_quote "$APP_PATH") && npm ci || npm install" >>"$LOG_FILE" 2>&1
                if ((GIT_RUN_BUILD == 1)); then
                    sudo -u "$DEPLOY_USER" -H env HOME="/home/$DEPLOY_USER" PATH="$NODE_PREFIX/bin:/usr/bin:/bin" bash -c "cd $(shell_quote "$APP_PATH") && npm run build" >>"$LOG_FILE" 2>&1
                fi
            fi
        fi

        sudo -u "$DEPLOY_USER" -H bash -c "cd $(shell_quote "$APP_PATH") && $(shell_quote "$PHP_BIN") artisan storage:link" >>"$LOG_FILE" 2>&1 || true
        sudo -u "$DEPLOY_USER" -H bash -c "cd $(shell_quote "$APP_PATH") && $(shell_quote "$PHP_BIN") artisan optimize" >>"$LOG_FILE" 2>&1 || true
    elif [[ $APP_TYPE == "node" && -f "$APP_PATH/package.json" ]]; then
        if selected PNPM; then
            sudo -u "$DEPLOY_USER" -H env HOME="/home/$DEPLOY_USER" PATH="$NODE_PREFIX/bin:/usr/bin:/bin" bash -c "cd $(shell_quote "$APP_PATH") && pnpm install --frozen-lockfile || pnpm install" >>"$LOG_FILE" 2>&1
        else
            sudo -u "$DEPLOY_USER" -H env HOME="/home/$DEPLOY_USER" PATH="$NODE_PREFIX/bin:/usr/bin:/bin" bash -c "cd $(shell_quote "$APP_PATH") && npm ci || npm install" >>"$LOG_FILE" 2>&1
        fi
    fi

    if [[ $APP_TYPE != "laravel" && $APP_TYPE != "node" && -f "$APP_PATH/package.json" ]] && selected NODE; then
        if selected PNPM; then
            sudo -u "$DEPLOY_USER" -H env HOME="/home/$DEPLOY_USER" PATH="$NODE_PREFIX/bin:/usr/bin:/bin" bash -c "cd $(shell_quote "$APP_PATH") && pnpm install --frozen-lockfile || pnpm install" >>"$LOG_FILE" 2>&1
            if ((GIT_RUN_BUILD == 1)); then
                sudo -u "$DEPLOY_USER" -H env HOME="/home/$DEPLOY_USER" PATH="$NODE_PREFIX/bin:/usr/bin:/bin" bash -c "cd $(shell_quote "$APP_PATH") && pnpm run build" >>"$LOG_FILE" 2>&1
            fi
        else
            sudo -u "$DEPLOY_USER" -H env HOME="/home/$DEPLOY_USER" PATH="$NODE_PREFIX/bin:/usr/bin:/bin" bash -c "cd $(shell_quote "$APP_PATH") && npm ci || npm install" >>"$LOG_FILE" 2>&1
            if ((GIT_RUN_BUILD == 1)); then
                sudo -u "$DEPLOY_USER" -H env HOME="/home/$DEPLOY_USER" PATH="$NODE_PREFIX/bin:/usr/bin:/bin" bash -c "cd $(shell_quote "$APP_PATH") && npm run build" >>"$LOG_FILE" 2>&1
            fi
        fi
    fi

    detect_web_root
    normalize_permissions
}

normalize_permissions() {
    [[ -d $APP_PATH ]] || return 0
    local served_root
    served_root=$(web_root)

    chown -R "$DEPLOY_USER:www-data" "$APP_PATH"
    find "$APP_PATH" -type d -exec chmod 750 {} +
    find "$APP_PATH" -type f -exec chmod 640 {} +

    if [[ -d $served_root ]]; then
        find "$served_root"             \( -path "$APP_PATH/.git" -o -path "$APP_PATH/node_modules" -o -path "$APP_PATH/vendor" \) -prune -o             -type d -exec chmod 755 {} +
        find "$served_root"             \( -path "$APP_PATH/.git" -o -path "$APP_PATH/node_modules" -o -path "$APP_PATH/vendor" \) -prune -o             -type f -exec chmod 644 {} +
    fi

    [[ -f "$APP_PATH/.env" ]] && chmod 640 "$APP_PATH/.env"
    [[ -d "$APP_PATH/.git" ]] && chmod -R go-rwx "$APP_PATH/.git"

    if [[ $APP_TYPE == "laravel" ]]; then
        install -d -o "$DEPLOY_USER" -g www-data -m 2770 "$APP_PATH/storage" "$APP_PATH/bootstrap/cache"
        chmod -R g+rwX "$APP_PATH/storage" "$APP_PATH/bootstrap/cache"
        find "$APP_PATH/storage" "$APP_PATH/bootstrap/cache" -type d -exec chmod 2770 {} +
        setfacl -R -m u:www-data:rwx -m d:u:www-data:rwx -m d:g:www-data:rwx "$APP_PATH/storage" "$APP_PATH/bootstrap/cache" || true
    fi
}


detect_web_root() {
    WEB_ROOT_PATH="$APP_PATH"

    if [[ $APP_TYPE == "node" || $APP_TYPE == "none" ]]; then
        return 0
    fi

    if [[ $APP_TYPE == "laravel" && -f "$APP_PATH/public/index.php" ]]; then
        WEB_ROOT_PATH="$APP_PATH/public"
    elif [[ -f "$APP_PATH/dist/index.html" ]]; then
        WEB_ROOT_PATH="$APP_PATH/dist"
    elif [[ -f "$APP_PATH/build/index.html" ]]; then
        WEB_ROOT_PATH="$APP_PATH/build"
    elif [[ -f "$APP_PATH/out/index.html" ]]; then
        WEB_ROOT_PATH="$APP_PATH/out"
    elif [[ -f "$APP_PATH/public/index.php" || -f "$APP_PATH/public/index.html" ]]; then
        WEB_ROOT_PATH="$APP_PATH/public"
    elif [[ -f "$APP_PATH/web/index.php" || -f "$APP_PATH/web/index.html" ]]; then
        WEB_ROOT_PATH="$APP_PATH/web"
    elif [[ -f "$APP_PATH/public_html/index.php" || -f "$APP_PATH/public_html/index.html" ]]; then
        WEB_ROOT_PATH="$APP_PATH/public_html"
    elif [[ -f "$APP_PATH/index.php" || -f "$APP_PATH/index.html" ]]; then
        WEB_ROOT_PATH="$APP_PATH"
    fi

    log "Detected web root: $WEB_ROOT_PATH"
}

web_root() {
    if [[ -z ${WEB_ROOT_PATH:-} || ! -d ${WEB_ROOT_PATH:-} ]]; then
        detect_web_root
    fi
    printf '%s' "$WEB_ROOT_PATH"
}

server_names_nginx() {
    local names="$DOMAIN"
    [[ -n $DOMAIN_ALIASES ]] && names+=" ${DOMAIN_ALIASES//,/ }"
    [[ -z $names ]] && names="_"
    printf '%s' "$names"
}

configure_nginx() {
    local root names config listen_http forwarded_proto real_ip_block="" fastcgi_proxy_block=""
    root=$(web_root)
    names=$(server_names_nginx)
    config="/etc/nginx/sites-available/$PROJECT_SLUG"
    forwarded_proto='$scheme'
    if [[ ${NETWORK_MODE:-direct} == "reverse_proxy" ]]; then
        forwarded_proto='$http_x_forwarded_proto'
        if [[ -n ${REVERSE_PROXY_IP:-} ]]; then
            real_ip_block=$(printf '    set_real_ip_from %s;\n    real_ip_header X-Forwarded-For;\n    real_ip_recursive on;' "$REVERSE_PROXY_IP")
        fi
        fastcgi_proxy_block='        fastcgi_param HTTP_X_FORWARDED_PROTO $http_x_forwarded_proto;'
        if [[ ${EXTERNAL_SCHEME:-http} == "https" ]]; then
            fastcgi_proxy_block+=$'\n        fastcgi_param HTTPS on;'
        fi
    fi
    if [[ $BIND_IP == "0.0.0.0" ]]; then
        listen_http=$'    listen 80;\n    listen [::]:80;'
    else
        listen_http="    listen $BIND_IP:80;"
    fi

    if [[ $APP_TYPE == "node" ]]; then
        cat >"$config" <<EOF
server {
$listen_http
    server_name $names;
$real_ip_block

    location / {
        proxy_pass http://127.0.0.1:$NODE_PORT;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $forwarded_proto;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }
}
EOF
    elif [[ $APP_TYPE == "php" || $APP_TYPE == "laravel" ]]; then
        cat >"$config" <<EOF
server {
$listen_http
    server_name $names;
$real_ip_block
    root $root;
    index index.php index.html;
    client_max_body_size 64m;

    location / {
        try_files \$uri \$uri/ /index.php?\$query_string;
    }

    location ~ \.php$ {
        include snippets/fastcgi-php.conf;
$fastcgi_proxy_block
        fastcgi_pass unix:$PHP_FPM_SOCKET;
    }

    location ~ /\. { deny all; }
}
EOF
    else
        cat >"$config" <<EOF
server {
$listen_http
    server_name $names;
$real_ip_block
    root $root;
    index index.html;
    location / { try_files \$uri \$uri/ =404; }
    location ~ /\. { deny all; }
}
EOF
    fi

    ln -sfn "$config" "/etc/nginx/sites-enabled/$PROJECT_SLUG"
    rm -f /etc/nginx/sites-enabled/default

    if selected REVERB; then
        cat >"/etc/nginx/sites-available/${PROJECT_SLUG}-reverb" <<EOF
server {
$listen_http
    server_name $REVERB_DOMAIN;
$real_ip_block

    location / {
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Scheme \$scheme;
        proxy_set_header SERVER_PORT \$server_port;
        proxy_set_header REMOTE_ADDR \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $forwarded_proto;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "Upgrade";
        proxy_pass http://127.0.0.1:$REVERB_PORT;
    }
}
EOF
        ln -sfn "/etc/nginx/sites-available/${PROJECT_SLUG}-reverb" "/etc/nginx/sites-enabled/${PROJECT_SLUG}-reverb"
    fi
    nginx -t >>"$LOG_FILE" 2>&1
    systemctl reload nginx
}

configure_apache() {
    local root names config vhost_bind
    root=$(web_root)
    names=${DOMAIN:-$PUBLIC_IP}
    config="/etc/apache2/sites-available/${PROJECT_SLUG}.conf"
    [[ $BIND_IP == "0.0.0.0" ]] && vhost_bind="*" || vhost_bind="$BIND_IP"

    if selected PHP; then
        a2enconf "php${PHP_VERSION}-fpm" >>"$LOG_FILE" 2>&1 || true
    fi
    local apache_proxy_env=""
    if [[ ${NETWORK_MODE:-direct} == "reverse_proxy" ]]; then
        a2enmod remoteip setenvif headers >>"$LOG_FILE" 2>&1 || true
        if [[ -n ${REVERSE_PROXY_IP:-} ]]; then
            cat > /etc/apache2/conf-available/quickdeploy-remoteip.conf <<EOF
RemoteIPHeader X-Forwarded-For
RemoteIPTrustedProxy $REVERSE_PROXY_IP
EOF
            a2enconf quickdeploy-remoteip >>"$LOG_FILE" 2>&1 || true
        fi
        if [[ ${EXTERNAL_SCHEME:-http} == "https" ]]; then
            apache_proxy_env="    SetEnvIf X-Forwarded-Proto https HTTPS=on"
        fi
    fi

    if [[ $APP_TYPE == "node" ]]; then
        cat >"$config" <<EOF
<VirtualHost $vhost_bind:80>
    ServerName $names
$apache_proxy_env
    ProxyPreserveHost On
    ProxyPass / http://127.0.0.1:$NODE_PORT/ upgrade=websocket
    ProxyPassReverse / http://127.0.0.1:$NODE_PORT/
    ErrorLog \${APACHE_LOG_DIR}/${PROJECT_SLUG}-error.log
    CustomLog \${APACHE_LOG_DIR}/${PROJECT_SLUG}-access.log combined
</VirtualHost>
EOF
    else
        cat >"$config" <<EOF
<VirtualHost $vhost_bind:80>
    ServerName $names
$apache_proxy_env
    DocumentRoot $root
    <Directory $root>
        Options FollowSymLinks
        AllowOverride All
        Require all granted
        DirectoryIndex index.php index.html
        <FilesMatch "^\.">
            Require all denied
        </FilesMatch>
    </Directory>
    ErrorLog \${APACHE_LOG_DIR}/${PROJECT_SLUG}-error.log
    CustomLog \${APACHE_LOG_DIR}/${PROJECT_SLUG}-access.log combined
</VirtualHost>
EOF
    fi
    if [[ -n $DOMAIN_ALIASES ]]; then
        sed -i "/ServerName/a\    ServerAlias ${DOMAIN_ALIASES//,/ }" "$config"
    fi
    a2ensite "${PROJECT_SLUG}.conf" >>"$LOG_FILE" 2>&1
    a2dissite 000-default.conf >>"$LOG_FILE" 2>&1 || true

    if selected REVERB; then
        cat >"/etc/apache2/sites-available/${PROJECT_SLUG}-reverb.conf" <<EOF
<VirtualHost $vhost_bind:80>
    ServerName $REVERB_DOMAIN
$apache_proxy_env
    ProxyPreserveHost On
    ProxyPass / http://127.0.0.1:$REVERB_PORT/ upgrade=websocket
    ProxyPassReverse / http://127.0.0.1:$REVERB_PORT/
    ErrorLog \${APACHE_LOG_DIR}/${PROJECT_SLUG}-reverb-error.log
    CustomLog \${APACHE_LOG_DIR}/${PROJECT_SLUG}-reverb-access.log combined
</VirtualHost>
EOF
        a2ensite "${PROJECT_SLUG}-reverb.conf" >>"$LOG_FILE" 2>&1
    fi
    apache2ctl configtest >>"$LOG_FILE" 2>&1
    systemctl reload apache2
}

configure_caddy() {
    local root site_address reverb_address caddyfile block="" bind_line="" global_options="" php_fastcgi_line
    root=$(web_root)
    if [[ -n $DOMAIN ]]; then
        local caddy_hosts="$DOMAIN" caddy_alias
        if [[ -n $DOMAIN_ALIASES ]]; then
            IFS=',' read -r -a _caddy_aliases <<<"$DOMAIN_ALIASES"
            for caddy_alias in "${_caddy_aliases[@]}"; do
                caddy_hosts+=", $caddy_alias"
            done
        fi
        if selected SSL; then
            site_address="$caddy_hosts"
        else
            site_address="http://$DOMAIN"
            if [[ -n $DOMAIN_ALIASES ]]; then
                for caddy_alias in "${_caddy_aliases[@]}"; do
                    site_address+=", http://$caddy_alias"
                done
            fi
        fi
    else
        site_address="http://$PUBLIC_IP"
    fi
    if [[ -n $REVERB_DOMAIN ]]; then
        if selected SSL; then reverb_address="$REVERB_DOMAIN"; else reverb_address="http://$REVERB_DOMAIN"; fi
    fi
    [[ $BIND_IP != "0.0.0.0" ]] && bind_line="    bind $BIND_IP\n"
    caddyfile="/etc/caddy/Caddyfile"

    if [[ -n $SSL_EMAIL ]]; then
        global_options+="    email $SSL_EMAIL\n"
    fi
    if [[ ${NETWORK_MODE:-direct} == "reverse_proxy" && -n ${REVERSE_PROXY_IP:-} ]]; then
        global_options+="    servers {\n        trusted_proxies static $REVERSE_PROXY_IP\n        trusted_proxies_strict\n    }\n"
    fi
    if [[ -n $global_options ]]; then
        block+="{\n$global_options}\n\n"
    fi

    block+="$site_address {\n$bind_line"
    if [[ $APP_TYPE == "node" ]]; then
        block+="    reverse_proxy 127.0.0.1:$NODE_PORT\n"
    elif [[ $APP_TYPE == "php" || $APP_TYPE == "laravel" ]]; then
        php_fastcgi_line="    php_fastcgi unix/$PHP_FPM_SOCKET"
        if [[ ${NETWORK_MODE:-direct} == "reverse_proxy" && ${EXTERNAL_SCHEME:-http} == "https" ]]; then
            php_fastcgi_line+=" {\n        env HTTPS on\n    }"
        fi
        block+="    root * $root\n    encode zstd gzip\n    @hidden path /.git/* /.env /.env.* /.ht*\n    respond @hidden 404\n$php_fastcgi_line\n    file_server\n"
    else
        block+="    root * $root\n    encode zstd gzip\n    @hidden path /.git/* /.env /.env.* /.ht*\n    respond @hidden 404\n    file_server\n"
    fi
    block+="}\n"

    if selected REVERB; then
        block+="\n$reverb_address {\n$bind_line    reverse_proxy 127.0.0.1:$REVERB_PORT\n}\n"
    fi
    printf '%b' "$block" >"$caddyfile"
    caddy validate --config "$caddyfile" --adapter caddyfile >>"$LOG_FILE" 2>&1
    systemctl restart caddy
}

configure_web() {
    selected WEB || return 0
    log "Generating the $WEB_SERVER configuration..."
    case "$WEB_SERVER" in
        nginx) configure_nginx ;;
        apache) configure_apache ;;
        caddy) configure_caddy ;;
    esac
}

write_wrapper() {
    local name=$1 command=$2
    local path="/usr/local/lib/quickdeploy/${name}.sh"
    install -d -m 755 /usr/local/lib/quickdeploy
    cat >"$path" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
cd $(shell_quote "$APP_PATH")
export HOME=$(shell_quote "/home/$DEPLOY_USER")
export PATH=$(shell_quote "${NODE_PREFIX:+$NODE_PREFIX/bin:}/usr/local/bin:/usr/bin:/bin")
export PORT=$(shell_quote "${NODE_PORT:-}")
exec /bin/bash -c $(shell_quote "exec $command")
EOF
    chmod 755 "$path"
    printf '%s' "$path"
}

configure_processes_systemd() {
    local wrapper unit
    if [[ $APP_TYPE == "node" ]]; then
        wrapper=$(write_wrapper "${PROJECT_SLUG}-node" "$NODE_START_COMMAND")
        unit="quickdeploy-${PROJECT_SLUG}-node.service"
        cat >"/etc/systemd/system/$unit" <<EOF
[Unit]
Description=QuickDeploy Node application $PROJECT_SLUG
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=$DEPLOY_USER
Group=www-data
WorkingDirectory=$APP_PATH
ExecStart=$wrapper
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=$APP_PATH

[Install]
WantedBy=multi-user.target
EOF
        SERVICES+=("$unit")
    fi

    if selected QUEUE; then
        wrapper=$(write_wrapper "${PROJECT_SLUG}-queue" "$PHP_BIN artisan queue:work --sleep=3 --tries=$QUEUE_TRIES --timeout=$QUEUE_TIMEOUT --queue=$QUEUE_NAMES")
        local i
        for ((i=1; i<=QUEUE_WORKERS; i++)); do
            unit="quickdeploy-${PROJECT_SLUG}-queue-${i}.service"
            cat >"/etc/systemd/system/$unit" <<EOF
[Unit]
Description=QuickDeploy Laravel queue $PROJECT_SLUG worker $i
After=network-online.target redis-server.service

[Service]
Type=simple
User=$DEPLOY_USER
Group=www-data
WorkingDirectory=$APP_PATH
ExecStart=$wrapper
Restart=always
RestartSec=3
TimeoutStopSec=3600
KillSignal=SIGTERM
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=$APP_PATH/storage $APP_PATH/bootstrap/cache

[Install]
WantedBy=multi-user.target
EOF
            SERVICES+=("$unit")
        done
    fi

    if selected REVERB; then
        wrapper=$(write_wrapper "${PROJECT_SLUG}-reverb" "$PHP_BIN artisan reverb:start --host=127.0.0.1 --port=$REVERB_PORT")
        unit="quickdeploy-${PROJECT_SLUG}-reverb.service"
        cat >"/etc/systemd/system/$unit" <<EOF
[Unit]
Description=QuickDeploy Laravel Reverb $PROJECT_SLUG
After=network-online.target redis-server.service

[Service]
Type=simple
User=$DEPLOY_USER
Group=www-data
WorkingDirectory=$APP_PATH
ExecStart=$wrapper
Restart=always
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ReadWritePaths=$APP_PATH/storage $APP_PATH/bootstrap/cache

[Install]
WantedBy=multi-user.target
EOF
        SERVICES+=("$unit")
    fi

    systemctl daemon-reload
    local service
    for service in "${SERVICES[@]}"; do
        systemctl enable --now "$service" >>"$LOG_FILE" 2>&1
    done
}

configure_processes_supervisor() {
    log "Installing Supervisor..."
    apt_install supervisor
    systemctl enable --now supervisor >>"$LOG_FILE" 2>&1
    local config="/etc/supervisor/conf.d/quickdeploy-${PROJECT_SLUG}.conf"
    : >"$config"
    local wrapper

    if [[ $APP_TYPE == "node" ]]; then
        wrapper=$(write_wrapper "${PROJECT_SLUG}-node" "$NODE_START_COMMAND")
        cat >>"$config" <<EOF
[program:quickdeploy-${PROJECT_SLUG}-node]
command=$wrapper
directory=$APP_PATH
user=$DEPLOY_USER
autostart=true
autorestart=true
stopasgroup=true
killasgroup=true
stdout_logfile=/var/log/quickdeploy-${PROJECT_SLUG}-node.log
stderr_logfile=/var/log/quickdeploy-${PROJECT_SLUG}-node-error.log

EOF
        SERVICES+=("supervisor:quickdeploy-${PROJECT_SLUG}-node")
    fi

    if selected QUEUE; then
        wrapper=$(write_wrapper "${PROJECT_SLUG}-queue" "$PHP_BIN artisan queue:work --sleep=3 --tries=$QUEUE_TRIES --timeout=$QUEUE_TIMEOUT --queue=$QUEUE_NAMES")
        cat >>"$config" <<EOF
[program:quickdeploy-${PROJECT_SLUG}-queue]
process_name=%(program_name)s_%(process_num)02d
command=$wrapper
directory=$APP_PATH
user=$DEPLOY_USER
numprocs=$QUEUE_WORKERS
autostart=true
autorestart=true
stopasgroup=true
killasgroup=true
stopwaitsecs=3600
stdout_logfile=/var/log/quickdeploy-${PROJECT_SLUG}-queue.log
stderr_logfile=/var/log/quickdeploy-${PROJECT_SLUG}-queue-error.log

EOF
        SERVICES+=("supervisor:quickdeploy-${PROJECT_SLUG}-queue")
    fi

    if selected REVERB; then
        wrapper=$(write_wrapper "${PROJECT_SLUG}-reverb" "$PHP_BIN artisan reverb:start --host=127.0.0.1 --port=$REVERB_PORT")
        cat >>"$config" <<EOF
[program:quickdeploy-${PROJECT_SLUG}-reverb]
command=$wrapper
directory=$APP_PATH
user=$DEPLOY_USER
autostart=true
autorestart=true
stopasgroup=true
killasgroup=true
stdout_logfile=/var/log/quickdeploy-${PROJECT_SLUG}-reverb.log
stderr_logfile=/var/log/quickdeploy-${PROJECT_SLUG}-reverb-error.log
EOF
        SERVICES+=("supervisor:quickdeploy-${PROJECT_SLUG}-reverb")
    fi

    supervisorctl reread >>"$LOG_FILE" 2>&1
    supervisorctl update >>"$LOG_FILE" 2>&1
}

configure_processes() {
    declare -ga SERVICES=()
    [[ $PROCESS_MANAGER != "none" ]] || return 0
    log "Configuring processes with $PROCESS_MANAGER..."
    case "$PROCESS_MANAGER" in
        systemd) configure_processes_systemd ;;
        supervisor) configure_processes_supervisor ;;
    esac
}

configure_cron() {
    selected CRON || return 0
    log "Configuring cron..."
    local cron_file="/etc/cron.d/quickdeploy-${PROJECT_SLUG}" cron_command_safe
    cron_command_safe=${CRON_COMMAND//%/\\%}
    {
        printf 'SHELL=/bin/bash\n'
        printf 'PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\n'
        printf '%s %s %s >> /var/log/quickdeploy-%s-cron.log 2>&1\n' "$CRON_EXPRESSION" "$DEPLOY_USER" "$cron_command_safe" "$PROJECT_SLUG"
    } >"$cron_file"
    chmod 644 "$cron_file"
    systemctl enable --now cron >>"$LOG_FILE" 2>&1
}

configure_ssh_server() {
    selected SSH_HARDEN || return 0
    log "Configuring the administrator account and server SSH..."
    if ! id "$SSH_ADMIN_USER" >/dev/null 2>&1; then
        adduser --disabled-password --gecos "" "$SSH_ADMIN_USER" >>"$LOG_FILE" 2>&1
    fi
    usermod -aG sudo "$SSH_ADMIN_USER"
    if [[ -n $SSH_ADMIN_PASSWORD ]]; then
        printf '%s:%s\n' "$SSH_ADMIN_USER" "$SSH_ADMIN_PASSWORD" | chpasswd
    fi
    if [[ -n $SSH_ADMIN_PUBLIC_KEY ]]; then
        install -d -o "$SSH_ADMIN_USER" -g "$SSH_ADMIN_USER" -m 700 "/home/$SSH_ADMIN_USER/.ssh"
        touch "/home/$SSH_ADMIN_USER/.ssh/authorized_keys"
        if ! grep -Fxq "$SSH_ADMIN_PUBLIC_KEY" "/home/$SSH_ADMIN_USER/.ssh/authorized_keys"; then
            printf '%s\n' "$SSH_ADMIN_PUBLIC_KEY" >>"/home/$SSH_ADMIN_USER/.ssh/authorized_keys"
        fi
        chown "$SSH_ADMIN_USER:$SSH_ADMIN_USER" "/home/$SSH_ADMIN_USER/.ssh/authorized_keys"
        chmod 600 "/home/$SSH_ADMIN_USER/.ssh/authorized_keys"
    fi

    local ports_config=""
    local port
    IFS=',' read -r -a _current_ports <<<"$CURRENT_SSH_PORTS"
    for port in "${_current_ports[@]}"; do
        validate_port "$port" && ports_config+="Port $port\n"
    done
    if ! tr ',' '\n' <<<"$CURRENT_SSH_PORTS" | grep -Fxq "$SSH_NEW_PORT"; then
        ports_config+="Port $SSH_NEW_PORT\n"
    fi

    install -d -m 755 /etc/ssh/sshd_config.d
    {
        printf '# Managed by QuickDeploy %s\n' "$SCRIPT_VERSION"
        printf '%b' "$ports_config"
        printf 'PermitRootLogin %s\n' "$SSH_ROOT_LOGIN"
        printf 'PasswordAuthentication %s\n' "$SSH_PASSWORD_AUTH"
        printf 'KbdInteractiveAuthentication no\n'
        printf 'PubkeyAuthentication yes\n'
        printf 'PermitEmptyPasswords no\n'
        printf 'MaxAuthTries 4\n'
        printf 'LoginGraceTime 30\n'
        printf 'X11Forwarding no\n'
    } > /etc/ssh/sshd_config.d/00-quickdeploy.conf
    chmod 600 /etc/ssh/sshd_config.d/00-quickdeploy.conf
    sshd -t
    systemctl reload ssh
}

configure_ufw() {
    selected UFW || return 0
    log "Configuring UFW..."
    apt_install ufw
    ufw default deny incoming >>"$LOG_FILE" 2>&1
    ufw default allow outgoing >>"$LOG_FILE" 2>&1

    local port
    IFS=',' read -r -a _ssh_ports <<<"$CURRENT_SSH_PORTS"
    for port in "${_ssh_ports[@]}"; do
        validate_port "$port" && ufw allow "$port/tcp" comment 'SSH current' >>"$LOG_FILE" 2>&1
    done
    if selected SSH_HARDEN; then
        ufw allow "$SSH_NEW_PORT/tcp" comment 'SSH QuickDeploy' >>"$LOG_FILE" 2>&1
    fi
    if selected WEB; then
        if [[ ${NETWORK_MODE:-direct} == "reverse_proxy" ]]; then
            if [[ -n ${REVERSE_PROXY_IP:-} ]]; then
                ufw allow from "$REVERSE_PROXY_IP" to any port 80 proto tcp comment 'HTTP from reverse proxy' >>"$LOG_FILE" 2>&1
            else
                ufw allow 80/tcp comment 'HTTP backend for reverse proxy' >>"$LOG_FILE" 2>&1
            fi
        else
            ufw allow 80/tcp comment 'HTTP' >>"$LOG_FILE" 2>&1
            selected SSL && ufw allow 443/tcp comment 'HTTPS' >>"$LOG_FILE" 2>&1
        fi
    fi
    if [[ -n $UFW_EXTRA_PORTS ]]; then
        IFS=',' read -r -a _ports <<<"$UFW_EXTRA_PORTS"
        for port in "${_ports[@]}"; do
            ufw allow "$port/tcp" comment 'QuickDeploy extra' >>"$LOG_FILE" 2>&1
        done
    fi
    ufw --force enable >>"$LOG_FILE" 2>&1
}

configure_fail2ban() {
    selected FAIL2BAN || return 0
    log "Configuring Fail2ban..."
    apt_install fail2ban
    local ports="$CURRENT_SSH_PORTS"
    if selected SSH_HARDEN && ! tr ',' '\n' <<<"$ports" | grep -Fxq "$SSH_NEW_PORT"; then
        ports+=",$SSH_NEW_PORT"
    fi
    local banaction_line=""
    selected UFW && banaction_line="banaction = ufw"
    cat >/etc/fail2ban/jail.d/quickdeploy.local <<EOF
[DEFAULT]
bantime = 1h
findtime = 10m
maxretry = 5
backend = systemd
$banaction_line

[sshd]
enabled = true
port = $ports
mode = aggressive
EOF
    fail2ban-client -t >>"$LOG_FILE" 2>&1
    systemctl enable --now fail2ban >>"$LOG_FILE" 2>&1
    systemctl restart fail2ban
}

configure_ssl() {
    selected SSL || return 0
    selected WEB || die "HTTPS was selected without a web server."
    if [[ $WEB_SERVER == "caddy" ]]; then
        log "Caddy manages ACME certificates automatically."
        systemctl restart caddy
        return 0
    fi

    log "Installing Certbot and issuing the Let's Encrypt certificate..."
    local -a main_domains=("-d" "$DOMAIN")
    local alias plugin_package plugin_name
    if [[ -n $DOMAIN_ALIASES ]]; then
        IFS=',' read -r -a _aliases <<<"$DOMAIN_ALIASES"
        for alias in "${_aliases[@]}"; do main_domains+=("-d" "$alias"); done
    fi

    case "$WEB_SERVER" in
        nginx)
            plugin_package="python3-certbot-nginx"
            plugin_name="nginx"
            ;;
        apache)
            plugin_package="python3-certbot-apache"
            plugin_name="apache"
            ;;
    esac
    apt_install certbot "$plugin_package"
    certbot --"$plugin_name" --non-interactive --agree-tos --redirect --email "$SSL_EMAIL" "${main_domains[@]}" >>"$LOG_FILE" 2>&1
    if selected REVERB; then
        certbot --"$plugin_name" --non-interactive --agree-tos --redirect --email "$SSL_EMAIL" -d "$REVERB_DOMAIN" >>"$LOG_FILE" 2>&1
    fi
    systemctl enable --now certbot.timer >>"$LOG_FILE" 2>&1 || true
}

create_backup_script() {
    selected BACKUPS || return 0
    log "Configuring backups..."
    local backup_dir="/var/backups/quickdeploy/$PROJECT_SLUG"
    local script="/usr/local/sbin/quickdeploy-backup-${PROJECT_SLUG}"
    install -d -m 700 "$backup_dir"
    cat >"$script" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
STAMP=\$(date '+%Y%m%d-%H%M%S')
DEST=$(shell_quote "$backup_dir")
mkdir -p "\$DEST"
EOF
    case "$DB_ENGINE" in
        mysql)
            cat >>"$script" <<EOF
mysqldump --single-transaction --routines --triggers --databases $(shell_quote "$DB_NAME") | zstd -T0 -q -o "\$DEST/database-\$STAMP.sql.zst"
EOF
            ;;
        mariadb)
            cat >>"$script" <<EOF
mariadb-dump --single-transaction --routines --triggers --databases $(shell_quote "$DB_NAME") | zstd -T0 -q -o "\$DEST/database-\$STAMP.sql.zst"
EOF
            ;;
        postgresql)
            cat >>"$script" <<EOF
sudo -u postgres pg_dump --format=custom $(shell_quote "$DB_NAME") > "\$DEST/database-\$STAMP.dump"
EOF
            ;;
    esac
    if ((BACKUP_INCLUDE_FILES == 1)) && [[ $APP_TYPE != "none" ]]; then
        cat >>"$script" <<EOF
tar --exclude='.git' --exclude='vendor' --exclude='node_modules' --exclude='storage/logs/*' -C $(shell_quote "$(dirname "$APP_PATH")") -cf - $(shell_quote "$(basename "$APP_PATH")") | zstd -T0 -q -o "\$DEST/files-\$STAMP.tar.zst"
EOF
    fi
    cat >>"$script" <<EOF
find "\$DEST" -type f -mtime +$(shell_quote "$BACKUP_RETENTION_DAYS") -delete
EOF
    chmod 700 "$script"

    local hour minute dow="*"
    hour=${BACKUP_TIME%:*}
    minute=${BACKUP_TIME#*:}
    [[ $BACKUP_SCHEDULE == "weekly" ]] && dow="0"
    cat >"/etc/cron.d/quickdeploy-${PROJECT_SLUG}-backup" <<EOF
$minute $hour * * $dow root $script >> /var/log/quickdeploy-${PROJECT_SLUG}-backup.log 2>&1
EOF
    chmod 644 "/etc/cron.d/quickdeploy-${PROJECT_SLUG}-backup"
}

create_deploy_script() {
    selected GIT || return 0
    log "Generating the Git deployment script..."
    local script="/usr/local/sbin/quickdeploy-deploy-${PROJECT_SLUG}"
    local known_hosts="/home/$DEPLOY_USER/.ssh/known_hosts"
    local deploy_env="HOME=/home/$DEPLOY_USER PATH=${NODE_PREFIX:+$NODE_PREFIX/bin:}/usr/local/bin:/usr/bin:/bin"
    if selected GIT_SSH_KEY; then
        deploy_env+=" GIT_SSH_COMMAND=$(shell_quote "ssh -p $GIT_SSH_PORT -i $GIT_KEY_PATH -o IdentitiesOnly=yes -o UserKnownHostsFile=$known_hosts")"
    fi

    cat >"$script" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
exec 9>/run/lock/quickdeploy-${PROJECT_SLUG}.lock
flock -n 9 || { echo 'A deployment is already running.' >&2; exit 1; }
cd $(shell_quote "$APP_PATH")
ONLY_IF_CHANGED=\${1:-}
run_deploy() {
    sudo -u $(shell_quote "$DEPLOY_USER") -H env $deploy_env "\$@"
}
run_deploy git fetch origin $(shell_quote "$GIT_BRANCH")
CURRENT_COMMIT=\$(run_deploy git rev-parse HEAD)
REMOTE_COMMIT=\$(run_deploy git rev-parse $(shell_quote "origin/$GIT_BRANCH"))
if [[ "\$ONLY_IF_CHANGED" == "--only-if-changed" && "\$CURRENT_COMMIT" == "\$REMOTE_COMMIT" ]]; then
    echo "No new commit was found."
    exit 0
fi
run_deploy git checkout $(shell_quote "$GIT_BRANCH")
run_deploy git pull --ff-only origin $(shell_quote "$GIT_BRANCH")
EOF
    if selected COMPOSER; then
        cat >>"$script" <<EOF
if [[ -f composer.json ]]; then
    run_deploy $(shell_quote "$PHP_BIN") /usr/local/bin/composer install --no-dev --prefer-dist --no-interaction --optimize-autoloader
fi
EOF
    fi
    if ((GIT_RUN_BUILD == 1)); then
        if selected PNPM; then
            cat >>"$script" <<'EOF'
if [[ -f package.json ]]; then
    run_deploy pnpm install --frozen-lockfile
    run_deploy pnpm run build
fi
EOF
        else
            cat >>"$script" <<'EOF'
if [[ -f package.json ]]; then
    run_deploy npm ci
    run_deploy npm run build
fi
EOF
        fi
    fi
    if [[ $APP_TYPE == "laravel" ]]; then
        if ((GIT_RUN_MIGRATIONS == 1)); then
            cat >>"$script" <<EOF
run_deploy $(shell_quote "$PHP_BIN") artisan migrate --force
EOF
        fi
        cat >>"$script" <<EOF
run_deploy $(shell_quote "$PHP_BIN") artisan optimize
run_deploy $(shell_quote "$PHP_BIN") artisan queue:restart || true
run_deploy $(shell_quote "$PHP_BIN") artisan reverb:restart || true
chown -R $(shell_quote "$DEPLOY_USER:www-data") storage bootstrap/cache
chmod -R g+rwX storage bootstrap/cache
EOF
    fi
    if [[ $PROCESS_MANAGER == "systemd" ]]; then
        local service
        for service in "${SERVICES[@]}"; do
            cat >>"$script" <<EOF
systemctl restart $(shell_quote "$service")
EOF
        done
    elif [[ $PROCESS_MANAGER == "supervisor" ]]; then
        if [[ $APP_TYPE == "node" ]]; then
            printf 'supervisorctl restart %q\n' "quickdeploy-${PROJECT_SLUG}-node" >>"$script"
        fi
        if selected QUEUE; then
            printf 'supervisorctl restart %q\n' "quickdeploy-${PROJECT_SLUG}-queue:*" >>"$script"
        fi
        if selected REVERB; then
            printf 'supervisorctl restart %q\n' "quickdeploy-${PROJECT_SLUG}-reverb" >>"$script"
        fi
    fi
    cat >>"$script" <<'EOF'
echo "Deployment completed."
EOF
    chmod 750 "$script"

    if [[ $GIT_DEPLOY_TRIGGER == "cron" ]]; then
        cat >"/etc/cron.d/quickdeploy-${PROJECT_SLUG}-git" <<EOF
*/$GIT_POLL_MINUTES * * * * root $script --only-if-changed >> /var/log/quickdeploy-${PROJECT_SLUG}-git.log 2>&1
EOF
        chmod 644 "/etc/cron.d/quickdeploy-${PROJECT_SLUG}-git"
        systemctl enable --now cron >>"$LOG_FILE" 2>&1
    fi
}

create_ssh_finalize_script() {
    selected SSH_HARDEN || return 0
    local first_current="${CURRENT_SSH_PORTS%%,*}"
    [[ $SSH_NEW_PORT != "$first_current" ]] || return 0
    local script="/usr/local/sbin/quickdeploy-finalize-ssh-${PROJECT_SLUG}"
    cat >"$script" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
[[ \${EUID:-\$(id -u)} -eq 0 ]] || { echo 'Run as root.' >&2; exit 1; }
cp /etc/ssh/sshd_config.d/00-quickdeploy.conf /etc/ssh/sshd_config.d/00-quickdeploy.conf.bak
sed -i '/^Port /d' /etc/ssh/sshd_config.d/00-quickdeploy.conf
printf 'Port %s\n' $(shell_quote "$SSH_NEW_PORT") >> /etc/ssh/sshd_config.d/00-quickdeploy.conf
sshd -t
systemctl reload ssh
if command -v ufw >/dev/null 2>&1; then
EOF
    local port
    IFS=',' read -r -a _current_ports <<<"$CURRENT_SSH_PORTS"
    for port in "${_current_ports[@]}"; do
        if [[ $port != "$SSH_NEW_PORT" ]]; then
            printf '  ufw --force delete allow %q/tcp || true\n' "$port" >>"$script"
        fi
    done
    cat >>"$script" <<EOF
fi
if [[ -f /etc/fail2ban/jail.d/quickdeploy.local ]]; then
  sed -ri 's/^port = .*/port = $SSH_NEW_PORT/' /etc/fail2ban/jail.d/quickdeploy.local
  systemctl restart fail2ban || true
fi
echo 'QuickDeploy rules for the old ports were removed. Verify the effective ports with: sshd -T | grep ^port'
EOF
    chmod 700 "$script"
}

create_credentials_report() {
    log "Generating the protected final report..."
    local report="$RUN_DIR/credentials.txt"
    local deploy_pub=""
    selected GIT_SSH_KEY && deploy_pub=$(cat "$GIT_KEY_PATH.pub")
    {
        printf 'QuickDeploy Ubuntu 26.04 — final report\n'
        printf 'Installer version: %s\n' "$SCRIPT_VERSION"
        printf 'Generated: %s\n\n' "$(date -Is)"
        printf 'PROJECT\n'
        printf '  Name: %s\n' "$PROJECT_NAME"
        printf '  Identifier: %s\n' "$PROJECT_SLUG"
        printf '  Type: %s\n' "$APP_TYPE"
        printf '  Directory: %s\n' "$APP_PATH"
        printf '  Web root: %s\n' "$(web_root)"
        printf '  Deployment user: %s (no system password unless one was set manually)\n' "$DEPLOY_USER"
        printf '  Domain: %s\n' "${DOMAIN:-none}"
        printf '  Aliases: %s\n' "${DOMAIN_ALIASES:-none}"
        printf '  Network topology: %s\n' "${NETWORK_MODE:-direct}"
        printf '  External protocol: %s\n' "${EXTERNAL_SCHEME:-http}"
        printf '  Public IP: %s\n' "${PUBLIC_IP:-not required}"
        printf '  Reverse proxy IP: %s\n' "${REVERSE_PROXY_IP:-none}"
        printf '  Local bind IP: %s\n' "$BIND_IP"
        printf '  Local global IPv6 addresses: %s\n\n' "${LOCAL_IPV6S:-none}"
        if [[ ${NETWORK_MODE:-direct} == "reverse_proxy" ]]; then
            printf '  Nginx Proxy Manager backend: http://%s:80\n\n' "$BIND_IP"
        fi

        printf 'STACK\n'
        printf '  Web server: %s\n' "$WEB_SERVER"
        printf '  PHP: %s\n' "${PHP_VERSION:-none}"
        printf '  Latest upstream PHP at configuration time: %s\n' "${PHP_UPSTREAM_LATEST:-not checked}"
        printf '  Node.js: %s\n' "${NODE_VERSION:-none}"
        if selected PNPM; then printf '  pnpm: %s\n' "$(/usr/local/bin/pnpm --version 2>/dev/null || echo installed)"; fi
        if selected COMPOSER; then printf '  Composer: %s\n' "$(/usr/local/bin/composer --version --no-ansi 2>/dev/null || echo installed)"; fi
        printf '  Redis: %s\n\n' "$(selected REDIS && echo yes || echo no)"

        printf 'DATABASE\n'
        printf '  Engine: %s\n' "$DB_ENGINE"
        if [[ $DB_ENGINE != "none" ]]; then
            printf '  Host: 127.0.0.1\n'
            printf '  Port: %s\n' "$([[ $DB_ENGINE == postgresql ]] && echo 5432 || echo 3306)"
            printf '  Database: %s\n' "$DB_NAME"
            printf '  Login: %s\n' "$DB_USER"
            printf '  Password: %s\n' "$DB_PASSWORD"
            printf '  Local administrator: sudo mysql / sudo mariadb / sudo -u postgres psql (depending on the engine)\n'
        fi
        printf '\n'

        if selected REVERB; then
            printf 'LARAVEL REVERB\n'
            printf '  Domain: %s\n' "$REVERB_DOMAIN"
            printf '  Internal port: %s\n' "$REVERB_PORT"
            printf '  REVERB_APP_ID: %s\n' "$REVERB_APP_ID"
            printf '  REVERB_APP_KEY: %s\n' "$REVERB_APP_KEY"
            printf '  REVERB_APP_SECRET: %s\n\n' "$REVERB_APP_SECRET"
        fi

        if selected GIT; then
            printf 'GIT / DEPLOYMENT\n'
            printf '  Repository: %s\n' "$GIT_REPO"
            printf '  Branch: %s\n' "$GIT_BRANCH"
            printf '  Deployment mode: %s%s\n' "$GIT_DEPLOY_TRIGGER" "$([[ $GIT_DEPLOY_TRIGGER == cron ]] && echo " every $GIT_POLL_MINUTES min" || true)"
            printf '  Deployment command: sudo /usr/local/sbin/quickdeploy-deploy-%s\n' "$PROJECT_SLUG"
            if selected GIT_SSH_KEY; then
                printf '  Host SSH: %s@%s:%s\n' "$GIT_SSH_USER" "$GIT_HOST" "$GIT_SSH_PORT"
                printf '  Private SSH key (DO NOT copy): %s\n' "$GIT_KEY_PATH"
                printf '  Public SSH key: %s\n' "$GIT_KEY_PATH.pub"
                printf '  Public key content: %s\n' "$deploy_pub"
                if [[ -n $GIT_SSH_PASSPHRASE ]]; then
                    printf '  The private key has a passphrase; the passphrase was not stored in the report.\n'
                fi
            fi
            printf '\n'
        fi

        printf 'SERVER SSH\n'
        printf '  Ports active after installation: %s and %s\n' "$CURRENT_SSH_PORTS" "$SSH_NEW_PORT"
        if selected SSH_HARDEN; then
            printf '  Administrator: %s\n' "$SSH_ADMIN_USER"
            printf '  PasswordAuthentication: %s\n' "$SSH_PASSWORD_AUTH"
            printf '  PermitRootLogin: %s\n' "$SSH_ROOT_LOGIN"
            [[ -n $SSH_ADMIN_PASSWORD ]] && printf '  Administrator password: %s\n' "$SSH_ADMIN_PASSWORD"
            if [[ $SSH_NEW_PORT != "${CURRENT_SSH_PORTS%%,*}" ]]; then
                printf '  After verifying login on the new port, run: sudo /usr/local/sbin/quickdeploy-finalize-ssh-%s\n' "$PROJECT_SLUG"
            fi
        fi
        printf '\n'

        printf 'SERVICES\n'
        local service
        if ((${#SERVICES[@]} > 0)); then
            for service in "${SERVICES[@]}"; do printf '  %s\n' "$service"; done
        else
            printf '  No long-running application services.\n'
        fi
        printf '\nBACKUP\n'
        if selected BACKUPS; then
            printf '  Directory: /var/backups/quickdeploy/%s\n' "$PROJECT_SLUG"
            printf '  Manual execution: sudo /usr/local/sbin/quickdeploy-backup-%s\n' "$PROJECT_SLUG"
            printf '  Schedule: %s %s; retention %s days\n' "$BACKUP_SCHEDULE" "$BACKUP_TIME" "$BACKUP_RETENTION_DAYS"
        else
            printf '  Not configured.\n'
        fi
        printf '\nFILES\n'
        printf '  Installer answers: %s\n' "$ANSWERS_FILE"
        printf '  Report: %s\n' "$report"
        printf '  Log: %s\n' "$LOG_FILE"
    } >"$report"
    chmod 600 "$report"
    CREDENTIALS_REPORT="$report"
}

health_check() {
    local label=$1
    shift
    if "$@" >>"$LOG_FILE" 2>&1; then
        log "Health check passed: $label"
        return 0
    fi
    HEALTH_FAILURES+=("$label")
    warn "Health check failed: $label. Installation files were kept; review $LOG_FILE."
    return 0
}

health_checks() {
    log "Performing final service checks..."
    HEALTH_FAILURES=()

    case "$WEB_SERVER" in
        nginx)
            health_check "Nginx configuration" nginx -t
            health_check "Nginx service" systemctl is-active --quiet nginx
            ;;
        apache)
            health_check "Apache configuration" apache2ctl configtest
            health_check "Apache service" systemctl is-active --quiet apache2
            ;;
        caddy)
            health_check "Caddy configuration" caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
            health_check "Caddy service" systemctl is-active --quiet caddy
            ;;
    esac

    if selected PHP; then
        health_check "PHP ${PHP_VERSION} FPM service" systemctl is-active --quiet "php${PHP_VERSION}-fpm"
    fi
    case "$DB_ENGINE" in
        mysql) health_check "MySQL service" systemctl is-active --quiet mysql ;;
        mariadb) health_check "MariaDB service" systemctl is-active --quiet mariadb ;;
        postgresql) health_check "PostgreSQL service" systemctl is-active --quiet postgresql ;;
    esac
    if selected REDIS; then
        health_check "Redis PING" bash -c 'redis-cli ping | grep -Fxq PONG'
    fi
    if selected FAIL2BAN; then
        health_check "Fail2ban service" systemctl is-active --quiet fail2ban
    fi

    if ((${#HEALTH_FAILURES[@]} > 0)); then
        local report="The installation completed, but these final checks need attention:\n\n"
        local item
        for item in "${HEALTH_FAILURES[@]}"; do report+="- $item\n"; done
        report+="\nNothing was removed or rolled back. Review the log:\n$LOG_FILE"
        ui_textbox_content "Installation completed with warnings" "$report"
    fi
    return 0
}

install_all() {
    install_base_packages
    check_service_conflicts
    ensure_deploy_user
    install_web_server
    install_php
    install_composer
    install_node
    install_pnpm
    install_database
    install_redis
    setup_git_ssh_key
    clone_repository
    ensure_app_skeleton
    configure_application
    configure_processes
    configure_web
    configure_cron
    configure_ssh_server
    configure_ufw
    configure_fail2ban
    configure_ssl
    create_backup_script
    create_deploy_script
    create_ssh_finalize_script
    create_credentials_report
    health_checks
}

main() {
    require_root
    require_ubuntu_2604
    bootstrap_ui
    ui_msg "QuickDeploy will first collect all selections and required data. Every questionnaire screen has a Back option. Installation will begin only after displaying the complete summary.\n\nVersion: $SCRIPT_VERSION"
    prepare_configuration
    install_all
    local final
    final="Installation completed.\n\nReport containing usernames and passwords:\n$CREDENTIALS_REPORT\n\nSaved installer answers:\n$ANSWERS_FILE\n\nLog:\n$LOG_FILE"
    if ((${#HEALTH_FAILURES[@]} > 0)); then
        final+="\n\nFinal service warnings: ${HEALTH_FAILURES[*]}"
    fi
    ui_msg "$final"
    printf '\n%s\n' "$final"
}

main "$@"
