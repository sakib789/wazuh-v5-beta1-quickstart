#!/usr/bin/env bash

set -euo pipefail

DEB_REPO_URL="https://packages-staging.xdrsiem.wazuh.info/pre-release/5.x/apt"
RPM_REPO_URL="https://packages-staging.xdrsiem.wazuh.info/pre-release/5.x/yum"
DOWNLOAD_DIR="/var/tmp/wazuh-5.0.0-beta1-packages"
PACKAGE_VERSION="5.0.0-beta1"
VERSION_GLOB="5.0.0-beta1*"
PACKAGE_MANAGER=""
PACKAGE_FORMAT=""
ARCH=""
CLEAN_INSTALL=0
CONFIGURE_STACK=1

usage() {
    cat <<'EOF'
Usage: install-wazuh-v5-beta1-vm.sh [options]

Downloads Wazuh 5.0.0 beta 1 packages using the published pre-release package
URLs and installs the local package files for these components:
  - wazuh-indexer
  - wazuh-manager
  - wazuh-dashboard

Supported package managers:
  - apt / dpkg
  - dnf
  - yum
  - zypper
  - rpm (install-only fallback)

Options:
    --repo-url <url>          Override the package base URL for the detected package format
    --deb-repo-url <url>      Override the DEB package base URL
    --rpm-repo-url <url>      Override the RPM package base URL
  --package-manager <name>  Force one of: apt, dnf, yum, zypper, rpm, dpkg
    --package-version <ver>   Package version to download. Default: 5.0.0-beta1
  --download-dir <path>     Directory used to store downloaded packages
    --version-glob <glob>     Version pattern used to locate local packages. Default: 5.0.0-beta1*
  --clean                   Purge existing Wazuh packages before installation
  --skip-config             Install packages only, skip single-node post-install configuration
  -h, --help                Show this help message

Examples:
  sudo ./install-wazuh-v5-beta1-vm.sh
  sudo ./install-wazuh-v5-beta1-vm.sh --clean
    sudo ./install-wazuh-v5-beta1-vm.sh --package-manager dnf
    sudo ./install-wazuh-v5-beta1-vm.sh --package-version 5.0.0-beta1

Notes:
  - The script downloads local packages first, then installs them using the native toolchain.
    - On RPM systems, raw rpm installation does not resolve dependencies. Prefer dnf, yum, or zypper.
    - Pre-release package URLs are resolved from the published staging URLs for each package.
EOF
}

log() {
    printf '[INFO] %s\n' "$*"
}

warn() {
    printf '[WARN] %s\n' "$*" >&2
}

fail() {
    printf '[ERROR] %s\n' "$*" >&2
    exit 1
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --repo-url)
                [[ $# -ge 2 ]] || fail "Missing value for --repo-url"
                DEB_REPO_URL="$2"
                RPM_REPO_URL="$2"
                shift 2
                ;;
            --deb-repo-url)
                [[ $# -ge 2 ]] || fail "Missing value for --deb-repo-url"
                DEB_REPO_URL="$2"
                shift 2
                ;;
            --rpm-repo-url)
                [[ $# -ge 2 ]] || fail "Missing value for --rpm-repo-url"
                RPM_REPO_URL="$2"
                shift 2
                ;;
            --package-manager)
                [[ $# -ge 2 ]] || fail "Missing value for --package-manager"
                PACKAGE_MANAGER="$2"
                shift 2
                ;;
            --package-version)
                [[ $# -ge 2 ]] || fail "Missing value for --package-version"
                PACKAGE_VERSION="$2"
                VERSION_GLOB="$2*"
                shift 2
                ;;
            --download-dir)
                [[ $# -ge 2 ]] || fail "Missing value for --download-dir"
                DOWNLOAD_DIR="$2"
                shift 2
                ;;
            --version-glob)
                [[ $# -ge 2 ]] || fail "Missing value for --version-glob"
                VERSION_GLOB="$2"
                shift 2
                ;;
            --clean)
                CLEAN_INSTALL=1
                shift
                ;;
            --skip-config)
                CONFIGURE_STACK=0
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                fail "Unknown option: $1"
                ;;
        esac
    done
}

require_root() {
    if [[ ${EUID:-$(id -u)} -ne 0 ]]; then
        fail "This script must be run as root"
    fi
}

normalize_package_manager() {
    case "$PACKAGE_MANAGER" in
        "")
            ;;
        apt|dpkg)
            PACKAGE_MANAGER="apt"
            PACKAGE_FORMAT="deb"
            ;;
        dnf|yum|zypper|rpm)
            PACKAGE_FORMAT="rpm"
            ;;
        *)
            fail "Unsupported package manager: $PACKAGE_MANAGER"
            ;;
    esac
}

detect_package_manager() {
    normalize_package_manager

    if [[ -n "$PACKAGE_MANAGER" ]]; then
        return 0
    fi

    if command -v apt-get >/dev/null 2>&1 && command -v dpkg >/dev/null 2>&1; then
        PACKAGE_MANAGER="apt"
        PACKAGE_FORMAT="deb"
    elif command -v dnf >/dev/null 2>&1; then
        PACKAGE_MANAGER="dnf"
        PACKAGE_FORMAT="rpm"
    elif command -v yum >/dev/null 2>&1; then
        PACKAGE_MANAGER="yum"
        PACKAGE_FORMAT="rpm"
    elif command -v zypper >/dev/null 2>&1; then
        PACKAGE_MANAGER="zypper"
        PACKAGE_FORMAT="rpm"
    elif command -v rpm >/dev/null 2>&1; then
        PACKAGE_MANAGER="rpm"
        PACKAGE_FORMAT="rpm"
    else
        fail "No supported package manager found"
    fi
}

detect_architecture() {
    local uname_arch

    uname_arch="$(uname -m)"

    case "$PACKAGE_FORMAT:$uname_arch" in
        deb:x86_64)
            ARCH="amd64"
            ;;
        deb:aarch64)
            ARCH="arm64"
            ;;
        deb:armv7l)
            ARCH="armhf"
            ;;
        rpm:amd64|rpm:x86_64)
            ARCH="x86_64"
            ;;
        rpm:arm64|rpm:aarch64)
            ARCH="aarch64"
            ;;
        rpm:armv7l)
            ARCH="armhfp"
            ;;
        *)
            ARCH="$uname_arch"
            ;;
    esac

    log "Detected package manager: $PACKAGE_MANAGER"
    log "Detected package format: $PACKAGE_FORMAT"
    log "Detected architecture: $ARCH"
}

install_prerequisites_deb() {
    export DEBIAN_FRONTEND=noninteractive

    cleanup_stale_deb_repos

    apt-get update
    apt-get install -y \
        curl debconf adduser procps ca-certificates
}

cleanup_stale_deb_repos() {
    local repo_file

    for repo_file in \
        /etc/apt/sources.list.d/wazuh-beta.list \
        /etc/apt/sources.list.d/wazuh.list
    do
        if [[ -f "$repo_file" ]]; then
            warn "Removing stale Wazuh APT source: $repo_file"
            rm -f "$repo_file"
        fi
    done
}

install_prerequisites_dnf() {
    dnf install -y \
        curl ca-certificates procps-ng
}

install_prerequisites_yum() {
    yum install -y \
        curl ca-certificates procps-ng
}

install_prerequisites_zypper() {
    zypper --non-interactive refresh
    zypper --non-interactive install curl ca-certificates procps
}

install_prerequisites() {
    log "Installing prerequisite packages"

    case "$PACKAGE_MANAGER" in
        apt)
            install_prerequisites_deb
            ;;
        dnf)
            install_prerequisites_dnf
            ;;
        yum)
            install_prerequisites_yum
            ;;
        zypper)
            install_prerequisites_zypper
            ;;
        rpm)
            command -v curl >/dev/null 2>&1 || fail "curl is required for raw rpm mode"
            ;;
    esac
}

configure_repository() {
    if [[ "$PACKAGE_FORMAT" == "deb" ]]; then
        log "Using DEB package base URL: $DEB_REPO_URL"
    else
        log "Using RPM package base URL: $RPM_REPO_URL"
    fi
}

package_url() {
    local package_name="$1"

    case "${package_name}:${ARCH}:${PACKAGE_FORMAT}" in
        wazuh-indexer:amd64:deb)
            printf '%s\n' "${DEB_REPO_URL%/}/pool/main/w/wazuh-indexer/wazuh-indexer_${PACKAGE_VERSION}_amd64.deb"
            ;;
        wazuh-indexer:arm64:deb)
            printf '%s\n' "${DEB_REPO_URL%/}/pool/main/w/wazuh-indexer/wazuh-indexer_${PACKAGE_VERSION}_arm64.deb"
            ;;
        wazuh-indexer:x86_64:rpm)
            printf '%s\n' "${RPM_REPO_URL%/}/wazuh-indexer-${PACKAGE_VERSION}.x86_64.rpm"
            ;;
        wazuh-indexer:aarch64:rpm)
            printf '%s\n' "${RPM_REPO_URL%/}/wazuh-indexer-${PACKAGE_VERSION}.aarch64.rpm"
            ;;
        wazuh-manager:amd64:deb)
            printf '%s\n' "${DEB_REPO_URL%/}/pool/main/w/wazuh-manager/wazuh-manager_${PACKAGE_VERSION}_amd64.deb"
            ;;
        wazuh-manager:arm64:deb)
            printf '%s\n' "${DEB_REPO_URL%/}/pool/main/w/wazuh-manager/wazuh-manager_${PACKAGE_VERSION}_arm64.deb"
            ;;
        wazuh-manager:x86_64:rpm)
            printf '%s\n' "${RPM_REPO_URL%/}/wazuh-manager-${PACKAGE_VERSION}.x86_64.rpm"
            ;;
        wazuh-manager:aarch64:rpm)
            printf '%s\n' "${RPM_REPO_URL%/}/wazuh-manager-${PACKAGE_VERSION}.aarch64.rpm"
            ;;
        wazuh-dashboard:amd64:deb)
            printf '%s\n' "${DEB_REPO_URL%/}/pool/main/w/wazuh-dashboard/wazuh-dashboard_${PACKAGE_VERSION}_amd64.deb"
            ;;
        wazuh-dashboard:arm64:deb)
            printf '%s\n' "${DEB_REPO_URL%/}/pool/main/w/wazuh-dashboard/wazuh-dashboard_${PACKAGE_VERSION}_arm64.deb"
            ;;
        wazuh-dashboard:x86_64:rpm)
            printf '%s\n' "${RPM_REPO_URL%/}/wazuh-dashboard-${PACKAGE_VERSION}.x86_64.rpm"
            ;;
        wazuh-dashboard:aarch64:rpm)
            printf '%s\n' "${RPM_REPO_URL%/}/wazuh-dashboard-${PACKAGE_VERSION}.aarch64.rpm"
            ;;
        *)
            fail "No published URL configured for ${package_name} (${PACKAGE_FORMAT}/${ARCH})"
            ;;
    esac
}

stop_services() {
    systemctl stop wazuh-dashboard >/dev/null 2>&1 || true
    systemctl stop wazuh-manager >/dev/null 2>&1 || true
    systemctl stop wazuh-indexer >/dev/null 2>&1 || true
}

purge_existing_packages_deb() {
    apt-get purge -y wazuh-dashboard wazuh-manager wazuh-indexer || true
    apt-get autoremove -y || true
}

purge_existing_packages_rpm() {
    case "$PACKAGE_MANAGER" in
        dnf)
            dnf remove -y wazuh-dashboard wazuh-manager wazuh-indexer || true
            ;;
        yum)
            yum remove -y wazuh-dashboard wazuh-manager wazuh-indexer || true
            ;;
        zypper)
            zypper --non-interactive remove wazuh-dashboard wazuh-manager wazuh-indexer || true
            ;;
        rpm)
            rpm -e wazuh-dashboard wazuh-manager wazuh-indexer || true
            ;;
    esac
}

purge_existing_packages() {
    if [[ "$CLEAN_INSTALL" -ne 1 ]]; then
        return 0
    fi

    warn "Purging existing Wazuh packages"
    if command -v systemctl >/dev/null 2>&1; then
        stop_services
    fi

    case "$PACKAGE_FORMAT" in
        deb)
            purge_existing_packages_deb
            ;;
        rpm)
            purge_existing_packages_rpm
            ;;
    esac
}

download_packages_deb() {
    local pkg
    local package_url
    local package_file

    pushd "$DOWNLOAD_DIR" >/dev/null
    rm -f wazuh-indexer_*.deb wazuh-manager_*.deb wazuh-dashboard_*.deb

    for pkg in wazuh-indexer wazuh-manager wazuh-dashboard; do
        package_file="${pkg}_${PACKAGE_VERSION}_${ARCH}.deb"
        package_url="$(package_url "$pkg")"
        log "Downloading $package_file"
        curl -fsSLo "$package_file" "$package_url"
    done

    popd >/dev/null
}

download_packages_dnf() {
    local pkg
    local package_url
    local package_file

    pushd "$DOWNLOAD_DIR" >/dev/null
    rm -f wazuh-indexer-*.rpm wazuh-manager-*.rpm wazuh-dashboard-*.rpm

    for pkg in wazuh-indexer wazuh-manager wazuh-dashboard; do
        package_file="${pkg}-${PACKAGE_VERSION}.${ARCH}.rpm"
        package_url="$(package_url "$pkg")"
        log "Downloading $package_file"
        curl -fsSLo "$package_file" "$package_url"
    done

    popd >/dev/null
}

download_packages_yum() {
    download_packages_dnf
}

download_packages_zypper() {
    download_packages_dnf
}

download_packages_rpm_direct() {
    local pkg
    local filename

    pushd "$DOWNLOAD_DIR" >/dev/null
    rm -f wazuh-indexer-*.rpm wazuh-manager-*.rpm wazuh-dashboard-*.rpm

    for pkg in wazuh-indexer wazuh-manager wazuh-dashboard; do
        filename="${pkg}-${PACKAGE_VERSION}.${ARCH}.rpm"
        curl -fsSLo "$filename" "$(package_url "$pkg")"
    done

    popd >/dev/null
}

download_packages() {
    mkdir -p "$DOWNLOAD_DIR"
    log "Downloading Wazuh packages into $DOWNLOAD_DIR"

    case "$PACKAGE_MANAGER" in
        apt)
            download_packages_deb
            ;;
        dnf)
            download_packages_dnf
            ;;
        yum)
            download_packages_yum
            ;;
        zypper)
            download_packages_zypper
            ;;
        rpm)
            download_packages_rpm_direct
            ;;
    esac
}

find_package() {
    local package_name="$1"
    local pattern
    local matches=()

    if [[ "$PACKAGE_FORMAT" == "deb" ]]; then
        pattern="$DOWNLOAD_DIR/${package_name}_${VERSION_GLOB}_*.deb"
    else
        pattern="$DOWNLOAD_DIR/${package_name}-${VERSION_GLOB}*.${ARCH}.rpm"
    fi

    shopt -s nullglob
    matches=($pattern)
    shopt -u nullglob

    if [[ ${#matches[@]} -eq 0 ]]; then
        fail "Package not found after download: $pattern"
    fi

    if [[ ${#matches[@]} -gt 1 ]]; then
        warn "Multiple matches found for $package_name, using ${matches[0]}"
    fi

    printf '%s\n' "${matches[0]}"
}

install_deb_packages() {
    local indexer_pkg
    local manager_pkg
    local dashboard_pkg

    indexer_pkg="$(find_package wazuh-indexer)"
    manager_pkg="$(find_package wazuh-manager)"
    dashboard_pkg="$(find_package wazuh-dashboard)"

    log "Installing $(basename "$indexer_pkg")"
    GENERATE_CERTS=true dpkg -i "$indexer_pkg" || apt-get install -f -y

    log "Installing $(basename "$manager_pkg")"
    dpkg -i "$manager_pkg" || apt-get install -f -y

    log "Installing $(basename "$dashboard_pkg")"
    dpkg -i "$dashboard_pkg" || apt-get install -f -y
}

install_rpm_packages() {
    local indexer_pkg
    local manager_pkg
    local dashboard_pkg

    indexer_pkg="$(find_package wazuh-indexer)"
    manager_pkg="$(find_package wazuh-manager)"
    dashboard_pkg="$(find_package wazuh-dashboard)"

    case "$PACKAGE_MANAGER" in
        dnf)
            log "Installing $(basename "$indexer_pkg")"
            GENERATE_CERTS=true dnf install -y "$indexer_pkg"
            log "Installing $(basename "$manager_pkg") and $(basename "$dashboard_pkg")"
            dnf install -y "$manager_pkg" "$dashboard_pkg"
            ;;
        yum)
            log "Installing $(basename "$indexer_pkg")"
            GENERATE_CERTS=true yum localinstall -y "$indexer_pkg"
            log "Installing $(basename "$manager_pkg") and $(basename "$dashboard_pkg")"
            yum localinstall -y "$manager_pkg" "$dashboard_pkg"
            ;;
        zypper)
            log "Installing $(basename "$indexer_pkg")"
            GENERATE_CERTS=true zypper --non-interactive install "$indexer_pkg"
            log "Installing $(basename "$manager_pkg") and $(basename "$dashboard_pkg")"
            zypper --non-interactive install "$manager_pkg" "$dashboard_pkg"
            ;;
        rpm)
            warn "Raw rpm installation does not resolve dependencies automatically"
            log "Installing $(basename "$indexer_pkg")"
            GENERATE_CERTS=true rpm -ivh --replacepkgs "$indexer_pkg"
            log "Installing $(basename "$manager_pkg")"
            rpm -ivh --replacepkgs "$manager_pkg"
            log "Installing $(basename "$dashboard_pkg")"
            rpm -ivh --replacepkgs "$dashboard_pkg"
            ;;
    esac
}

install_downloaded_packages() {
    case "$PACKAGE_FORMAT" in
        deb)
            install_deb_packages
            ;;
        rpm)
            install_rpm_packages
            ;;
    esac
}

manager_config_path() {
    if [[ -f /var/wazuh-manager/etc/wazuh-manager.conf ]]; then
        printf '%s\n' /var/wazuh-manager/etc/wazuh-manager.conf
    elif [[ -f /var/ossec/etc/ossec.conf ]]; then
        printf '%s\n' /var/ossec/etc/ossec.conf
    else
        printf '%s\n' /var/wazuh-manager/etc/wazuh-manager.conf
    fi
}

configure_manager_certs() {
    if [[ ! -d /etc/wazuh-indexer/certs ]]; then
        warn "Indexer certificates directory not found: /etc/wazuh-indexer/certs"
        return 0
    fi

    mkdir -p /var/wazuh-manager/etc/certs
    cp /etc/wazuh-indexer/certs/root-ca.pem /var/wazuh-manager/etc/certs/root-ca.pem
    cp /etc/wazuh-indexer/certs/indexer.pem /var/wazuh-manager/etc/certs/manager.pem
    cp /etc/wazuh-indexer/certs/indexer-key.pem /var/wazuh-manager/etc/certs/manager-key.pem
    chmod 0500 /var/wazuh-manager/etc/certs
    chmod 0400 /var/wazuh-manager/etc/certs/*
    chown -R wazuh-manager:wazuh-manager /var/wazuh-manager/etc/certs
}

configure_manager_indexer_connection() {
    local manager_conf

    manager_conf="$(manager_config_path)"

    if [[ ! -f "$manager_conf" ]]; then
        warn "Manager configuration file not found: $manager_conf"
        return 0
    fi

    sed -i '/<indexer>/,/<\/indexer>/c\
  <indexer>\
    <hosts>\
      <host>https://localhost:9200</host>\
    </hosts>\
    <ssl>\
      <certificate_authorities>\
                <ca>/var/wazuh-manager/etc/certs/root-ca.pem</ca>\
      </certificate_authorities>\
            <certificate>/var/wazuh-manager/etc/certs/manager.pem</certificate>\
            <key>/var/wazuh-manager/etc/certs/manager-key.pem</key>\
    </ssl>\
  </indexer>' "$manager_conf"
}

configure_dashboard_certs() {
    if [[ ! -d /etc/wazuh-indexer/certs ]]; then
        warn "Indexer certificates directory not found: /etc/wazuh-indexer/certs"
        return 0
    fi

    mkdir -p /etc/wazuh-dashboard/certs
    cp /etc/wazuh-indexer/certs/indexer.pem /etc/wazuh-dashboard/certs/dashboard.pem
    cp /etc/wazuh-indexer/certs/indexer-key.pem /etc/wazuh-dashboard/certs/dashboard-key.pem
    cp /etc/wazuh-indexer/certs/root-ca.pem /etc/wazuh-dashboard/certs/root-ca.pem
    chmod 0500 /etc/wazuh-dashboard/certs
    chmod 0400 /etc/wazuh-dashboard/certs/*
    chown -R wazuh-dashboard:wazuh-dashboard /etc/wazuh-dashboard/certs
}

configure_single_node_stack() {
    if [[ "$CONFIGURE_STACK" -ne 1 ]]; then
        return 0
    fi

    if ! command -v systemctl >/dev/null 2>&1; then
        warn "systemctl not found, skipping automatic service configuration"
        return 0
    fi

    log "Configuring single-node Wazuh stack"

    systemctl daemon-reload
    systemctl enable wazuh-indexer
    systemctl start wazuh-indexer

    if [[ -x /usr/share/wazuh-indexer/bin/indexer-security-init.sh ]]; then
        /usr/share/wazuh-indexer/bin/indexer-security-init.sh
    else
        warn "Indexer security initialization script not found"
    fi

    configure_manager_certs
    configure_manager_indexer_connection

    systemctl enable wazuh-manager
    systemctl start wazuh-manager

    configure_dashboard_certs

    systemctl enable wazuh-dashboard
    systemctl start wazuh-dashboard
}

print_summary() {
    local ip_address
    local repo_url

    ip_address="$(hostname -I 2>/dev/null | awk '{print $1}')"

    if [[ "$PACKAGE_FORMAT" == "deb" ]]; then
        repo_url="$DEB_REPO_URL"
    else
        repo_url="$RPM_REPO_URL"
    fi

    printf '\n'
    printf '======================================================\n'
    printf ' WAZUH PACKAGE INSTALL COMPLETE\n'
    printf ' Package manager: %s\n' "$PACKAGE_MANAGER"
    printf ' Package format: %s\n' "$PACKAGE_FORMAT"
    printf ' Download dir: %s\n' "$DOWNLOAD_DIR"
    printf ' Version match: %s\n' "$VERSION_GLOB"
    printf ' Repository: %s\n' "$repo_url"
    if [[ -n "$ip_address" ]]; then
        printf ' Dashboard: https://%s\n' "$ip_address"
    fi
    printf '======================================================\n'
    printf '\n'
}

main() {
    parse_args "$@"
    require_root
    detect_package_manager
    detect_architecture
    install_prerequisites
    configure_repository
    purge_existing_packages
    download_packages
    install_downloaded_packages
    configure_single_node_stack
    print_summary
}

main "$@"
