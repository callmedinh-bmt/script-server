#!/bin/bash
set -euo pipefail

IFS=$'\n\t'

# Config

ORACLE_JDK_DEB_URL="https://download.oracle.com/java/25/latest/jdk-25_linux-x64_bin.deb"

GO_TGZ_URL="https://go.dev/dl/go1.25.3.linux-amd64.tar.gz"

NVM_INSTALL_URL="https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh"

# **Export config variables**

export ORACLE_JDK_DEB_URL GO_TGZ_URL NVM_INSTALL_URL

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
RESET='\033[0m'

step() { printf '%b[INFO] %s%b\n' "$GREEN" "$1" "$RESET"; }
warn() { printf '%b[WARN] %s%b\n' "$YELLOW" "$1" "$RESET"; }

fail() { printf '%b[ERROR] Error at line %s%b\n' "$RED" "$1" "$RESET" >&2; exit 1; }

trap 'fail $LINENO' ERR

# --- Define installation functions ---
install_jdk() {
    if command -v java >/dev/null 2>&1 && java -version 2>&1 | grep -q '25'; then
        step "Skip: Oracle JDK 25 is already installed"
        return
    fi
    step "Start: Installing Oracle JDK 25"
    wget -q "${ORACLE_JDK_DEB_URL}" -O /tmp/jdk-25.deb
    sudo apt install -y /tmp/jdk-25.deb
    rm -f /tmp/jdk-25.deb
    step "Done: Oracle JDK 25"
}

install_go() {
    if command -v go >/dev/null 2>&1 && go version | grep -q 'go1.25.3'; then
        step "Skip: Go 1.25.3 is already installed"
        return
    fi
    step "Start: Installing Go 1.25.3"
    wget -q "${GO_TGZ_URL}" -O /tmp/go.tgz
    sudo rm -rf /usr/local/go
    sudo tar -C /usr/local -xzf /tmp/go.tgz
    rm -f /tmp/go.tgz
    if ! grep -q "/usr/local/go/bin" ~/.bashrc; then
      echo 'export PATH=$PATH:/usr/local/go/bin' >> ~/.bashrc
    fi
    step "Done: Go 1.25.3"
}

install_nvm_node() {
    export NVM_DIR="$HOME/.nvm"
    # shellcheck disable=SC1091
    [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
    if command -v nvm >/dev/null 2>&1 && nvm ls 24 2>/dev/null | grep -Eq 'v24\.'; then
        step "Skip: nvm and Node.js 24 are already installed"
        return
    fi
    step "Start: Installing nvm & Node.js 24"
    curl -fsSL "${NVM_INSTALL_URL}" | bash
    # Activate nvm immediately in this sub-shell to install node
    export NVM_DIR="$HOME/.nvm"
    # shellcheck disable=SC1091
    [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
    nvm install 24
    step "Done: nvm & Node.js 24"
}

install_docker() {
    if command -v docker >/dev/null 2>&1; then
        step "Skip: Docker is already installed"
        return
    fi
    step "Start: Installing Docker Engine"
    sudo mkdir -p /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | sudo gpg --dearmor --yes -o /etc/apt/keyrings/docker.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" | sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
    sudo apt update
    sudo apt install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    sudo usermod -aG docker "$USER"
    step "Done: Docker Engine"
}

# --- Execution ---

step "[1/4] Update system"
sudo apt update && sudo apt upgrade -y

step "[2/4] Install base tools and Groovy"
sudo apt install -y python3 python3-pip curl wget tar ca-certificates gnupg lsb-release groovy

step "[3/4] Install JDK, Go, nvm+Node, and Docker sequentially (skip installed versions)"
install_jdk
install_go
install_nvm_node
install_docker

step "[4/4] Show versions"
# **Activate environment variables for the current shell**
export PATH=$PATH:/usr/local/go/bin
export NVM_DIR="$HOME/.nvm"
# shellcheck disable=SC1091
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
step "Java:   $(java -version 2>&1 | head -n1)"
step "Go:     $(go version)"
step "Groovy: $(command -v groovy &>/dev/null && groovy --version | head -n1 || echo 'Not found')"
step "Python: $(python3 --version)"
step "Pip:    $(pip3 --version)"
# Ensure nvm is sourced to find node
step "Node:   $(command -v node &>/dev/null && node -v || echo 'Not found (run: source ~/.nvm/nvm.sh)')"
step "NPM:    $(command -v npm &>/dev/null && npm -v || echo 'Not found')"
step "Docker: $(docker --version)"
warn "Re-login or run 'newgrp docker' to use Docker without sudo."
