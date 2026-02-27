#!/usr/bin/env bash
# Draait op de Proxmox host

set -e



run_step() {
  local label="$1"
  shift
  if ! "$@"; then
    echo "FOUT bij stap: $label" >&2
    exit 1
  fi
}


# ===== INTERACTIEVE INPUT-STEPS =====
step_host_container_name() {
  echo
  read -rp "Geef een naam voor de container (hostname): " HN
  if [[ -z "$HN" ]]; then
    echo "FOUT: Containernaam mag niet leeg zijn." >&2
    exit 1
  fi
}

step_host_root_password() {
  echo
  read -rsp "Geef een root-wachtwoord voor de container (laat leeg voor automatisch): " ROOT_PW
  echo
  if [[ -z "$ROOT_PW" ]]; then
    # Genereer een sterk wachtwoord als niets is opgegeven
    if command -v openssl >/dev/null 2>&1; then
      ROOT_PW=$(openssl rand -base64 18 | tr -dc 'A-Za-z0-9!@#%_+=' | head -c 16)
    else
      ROOT_PW=$(tr -dc 'A-Za-z0-9!@#%_+=' < /dev/urandom | head -c 16)
    fi
    echo "[INFO] Geen wachtwoord opgegeven, automatisch gegenereerd: $ROOT_PW"
  fi
}

step_host_check_github_repo() {
  echo
  read -rp "Geef de volledige HTTPS GitHub repo-URL (bv. https://github.com/user/repo.git): " GIT_REPO
  if [[ -z "$GIT_REPO" ]]; then
    echo "FOUT: Repo-URL mag niet leeg zijn." >&2
    exit 1
  fi
  REPO_DISPLAY="$GIT_REPO"
  read -rp "Authenticatie via (1) publiek, (2) Personal Access Token (PAT)? [1/2]: " GIT_AUTH_METHOD
  if [[ "$GIT_AUTH_METHOD" == "2" ]]; then
    read -rp "Voer je GitHub Personal Access Token (PAT) in (let op: token moet 'Contents: Read-only' rechten hebben voor deze repo): " GIT_PAT
    echo
    if [[ -z "$GIT_PAT" ]]; then
      echo "FOUT: PAT mag niet leeg zijn." >&2
      exit 1
    fi
    # Vervang https:// door https://<token>@
    GIT_REPO="${GIT_REPO/https:\/\//https:\/\/$GIT_PAT@}"
  fi
}

# Installeer basispakketten in de container
step_container_install_base_packages() {
  echo "[STEP] Installeer basispakketten (git, curl, python, cron) in de container"
  pct exec "$CTID" -- bash -c "set -e; apt-get update; apt-get -y upgrade; apt-get install -y git curl openssh-client python3 python3-venv cron"
  if [[ $? -ne 0 ]]; then
    echo "FOUT: Installatie basispakketten mislukt" >&2
    exit 1
  fi
}

# Installeer uv in de container indien nodig
step_container_install_uv() {
  echo "[STEP] Installeer uv in de container (indien nodig)"
  pct exec "$CTID" -- bash -c "set -e; if [ ! -x '$UV_BIN' ]; then curl -LsSf https://astral.sh/uv/install.sh | sh; fi"
  if [[ $? -ne 0 ]]; then
    echo "FOUT: Installatie van uv is mislukt" >&2
    exit 1
  fi
}

# Clone of pull de repo in de container

# Substap 5.1: Maak app directory aan
step_container_make_appdir() {
  echo "[STEP 5.1] Maak app directory aan in de container ($APP_DIR)"
  pct exec "$CTID" -- bash -c "mkdir -p '$APP_DIR'"
  if [[ $? -ne 0 ]]; then
    echo "FOUT: Aanmaken van app directory is mislukt" >&2
    exit 1
  fi
}

# Substap 5.2: Check of .git directory bestaat
step_container_check_gitdir() {
  echo "[STEP 5.2] Check of $APP_DIR/.git bestaat in de container"
  pct exec "$CTID" -- bash -c "[ -d '$APP_DIR/.git' ]"
  return $?
}

# Substap 5.3: Clone de repo
step_container_clone_repo() {
  echo "[STEP 5.3] Clone de repo in de container"
  pct exec "$CTID" -- bash -c "timeout 120 git clone '$GIT_REPO' '$APP_DIR'" 2>&1
  if [[ $? -ne 0 ]]; then
    echo "FOUT: Clonen van de repo is mislukt" >&2
    exit 1
  fi
}

# Substap 5.4: Pull de repo
step_container_pull_repo() {
  echo "[STEP 5.4] Pull de repo in de container"
  pct exec "$CTID" -- bash -c "cd '$APP_DIR' && timeout 120 git pull" 2>&1
  if [[ $? -ne 0 ]]; then
    echo "FOUT: Updaten (pull) van de repo is mislukt" >&2
    exit 1
  fi
}

# Hoofdstep: bepaal of clone of pull
step_container_clone_or_pull_repo() {
  run_step "Stap 5.1: Maak appdir" step_container_make_appdir
  step_container_check_gitdir
  if [[ $? -ne 0 ]]; then
    run_step "Stap 5.3: Clone repo" step_container_clone_repo
  else
    run_step "Stap 5.4: Pull repo" step_container_pull_repo
  fi
}

# Voer uv sync uit voor dependencies
step_container_uv_sync() {
  echo "[STEP] Voer uv sync uit voor dependencies"
  pct exec "$CTID" -- bash -c "set -e; cd '$APP_DIR'; if [ -f 'pyproject.toml' ] || [ -f 'requirements.txt' ] || [ -f 'requirements.in' ]; then '$UV_BIN' sync; fi"
  if [[ $? -ne 0 ]]; then
    echo "FOUT: uv sync is mislukt" >&2
    exit 1
  fi
}

# Maak logdirectory aan
step_container_create_logdir() {
  echo "[STEP] Maak logdirectory aan in de container"
  pct exec "$CTID" -- bash -c "set -e; mkdir -p /var/log/python-job"
  if [[ $? -ne 0 ]]; then
    echo "FOUT: Aanmaken van logdirectory is mislukt" >&2
    exit 1
  fi
}

# Stel cronjob in voor de app
step_container_setup_cron() {
  echo "[STEP] Stel cronjob in voor de app in de container"
  pct exec "$CTID" -- bash -c "set -e; CRON_ENV='PATH=/root/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'; (crontab -l 2>/dev/null; echo \"\${CRON_ENV}\n$CRON_SCHEDULE cd $APP_DIR && $UV_BIN sync && $UV_BIN run $PYTHON_SCRIPT >> /var/log/python-job/job.log 2>&1\") | crontab -; systemctl enable cron; systemctl restart cron"
  if [[ $? -ne 0 ]]; then
    echo "FOUT: Instellen van cronjob is mislukt" >&2
    exit 1
  fi
  # Controleer of de crontab correct is ingesteld
  echo "[CHECK] Controleer crontab in de container:"
  pct exec "$CTID" -- crontab -l
  # Check of de verwachte opdracht in de crontab staat
  pct exec "$CTID" -- crontab -l | grep -q "$PYTHON_SCRIPT"
  if [[ $? -ne 0 ]]; then
    echo "FOUT: Cronjob lijkt niet correct ingesteld (script $PYTHON_SCRIPT niet gevonden in crontab)" >&2
    exit 1
  fi
}

# Update motd met IP-adres
step_container_update_motd_ip() {
  echo "[STEP] Update /etc/motd met IP-adres in de container"
  pct exec "$CTID" -- bash -c "set -e; if command -v hostname >/dev/null 2>&1; then IP=\$(hostname -I | awk '{print \$1}'); sed -i '/IP Address:/d' /etc/motd 2>/dev/null || true; echo \"IP Address: \$IP\" >> /etc/motd; fi"
  if [[ $? -ne 0 ]]; then
    echo "FOUT: Bijwerken van motd is mislukt" >&2
    exit 1
  fi
}

# Update container description met info
step_container_update_container_description() {
  echo "[STEP] Update container description met info"
  IP=""
  for i in {1..10}; do
    IP=$(pct exec "$CTID" -- hostname -I 2>/dev/null | awk '{print $1}')
    if [[ -n "$IP" ]]; then
      break
    fi
    sleep 3
  done
  if [[ -n "$IP" ]]; then
    # Vraag om extra beschrijving (editable notes)
    echo
    read -erp "Voer optionele extra beschrijving/notes in voor de container (meerdere regels, eindig met een lege regel):\n" EXTRA_NOTES
    while IFS= read -r line; do
      [[ -z "$line" ]] && break
      EXTRA_NOTES+=$'\n'$line
    done
    # Voeg hostnaam toe
    HOSTNAME_HOST=$(hostname)
    read -r -d '' DESC <<EOF
Python uv cron container

Host (Proxmox): $HOSTNAME_HOST
Containernaam: $HN
IP address: $IP

Root password: $ROOT_PW

Repo: $REPO_DISPLAY
Script: $PYTHON_SCRIPT
Cron: $CRON_SCHEDULE
EOF
    if [[ -n "$EXTRA_NOTES" ]]; then
      DESC+=$'\n\nNotes:\n'$EXTRA_NOTES
    fi
    pct set "$CTID" -description "$DESC"
    if [[ $? -ne 0 ]]; then
      echo "FOUT: Bijwerken van container description is mislukt" >&2
      exit 1
    fi
  else
    msg_warn "Kon IP niet ophalen voor CT ${CTID} (mogelijk nog geen DHCP lease)."
    exit 1
  fi
}

# Zet root-wachtwoord in de container
step_container_set_root_password() {
  echo "[STEP] Zet root-wachtwoord in de container"
  if [[ -n "$ROOT_PW" ]]; then
    echo "root:${ROOT_PW}" | pct exec "$CTID" -- chpasswd
    if [[ $? -ne 0 ]]; then
      echo "FOUT: Instellen van root-wachtwoord is mislukt" >&2
      exit 1
    fi
  else
    msg_warn "ROOT_PW is leeg; root-wachtwoord niet ingesteld in de container."
    exit 1
  fi
}

# START HOOFDPROGRAMMA
# ================== BASIS-INFO OVER DE APP ==================
APP="Python uv cron"
var_tags="${var_tags:-python;uv;cron}"     # tags voor in Proxmox
var_cpu="${var_cpu:-1}"                    # CPU cores
var_ram="${var_ram:-512}"                  # RAM in MB
var_disk="${var_disk:-4}"                  # Disk in GB
var_os="${var_os:-debian}"                 # debian/ubuntu/alpine
var_version="${var_version:-13}"           # Debian 13
var_unprivileged="${var_unprivileged:-1}"  # unprivileged LXC

# App specifieke defaults
APP_DIR="${APP_DIR:-/opt/app}"
PYTHON_SCRIPT="${PYTHON_SCRIPT:-main.py}"
CRON_SCHEDULE="${CRON_SCHEDULE:-0 7-22 * * *}"
UV_BIN="${UV_BIN:-/root/.local/bin/uv}"

# ================== STANDAARD COMMUNITY-SCRIPTS FLOW ==================

# Community-scripts core inladen (nieuwe locatie / ProxmoxVED)
source <(curl -fsSL https://git.community-scripts.org/community-scripts/ProxmoxVED/raw/branch/main/misc/build.func)
if [[ $? -ne 0 ]]; then
  echo "FOUT: Community-scripts core kon niet worden ingeladen!" >&2
  exit 1
fi

header_info "$APP"
variables
color
catch_errors

# ===== UITVOEREN VAN ALLE STAPPEN =====

run_step "Stap 0: Containernaam" step_host_container_name
run_step "Stap 1: Root-wachtwoord" step_host_root_password
run_step "Stap 2: GitHub repo en authenticatie" step_host_check_github_repo

# Zet de hostname voor de community build scripts
export var_hostname="$HN"

echo
echo "Samenvatting invoer:"
echo "  - Containernaam   : $HN"
echo "  - Root wachtwoord : $ROOT_PW"
echo "  - Git methode     : $GIT_AUTH_METHOD"
echo "  - Git repo        : $REPO_DISPLAY"
echo "  - App directory   : $APP_DIR"
echo "  - Script          : $PYTHON_SCRIPT"
echo "  - Cron schedule   : $CRON_SCHEDULE"
echo

# ================== CONTAINER MAKEN EN CONFIGUREREN ==================
start 
build_container          # Maakt de Debian 13 LXC met DHCP (via build.func logica)
echo "[INFO] De curl 404-error na container creatie is normaal: er is geen community installatiescript voor deze app nodig."
description              # Standaard description

# Losse installatie-steps in container
run_step "Stap 3: Installeer basispakketten" step_container_install_base_packages
run_step "Stap 4: Installeer uv" step_container_install_uv
run_step "Stap 5: Clone/pull repo" step_container_clone_or_pull_repo
run_step "Stap 6: uv sync dependencies" step_container_uv_sync
run_step "Stap 7: Maak logdirectory" step_container_create_logdir
run_step "Stap 8: Stel cronjob in" step_container_setup_cron
run_step "Stap 9: Update motd met IP" step_container_update_motd_ip
run_step "Stap 10: Update container description" step_container_update_container_description
run_step "Stap 11: Zet root-wachtwoord" step_container_set_root_password


msg_ok "Completed Successfully!"
echo -e "${CREATING}${GN}${APP} setup has been successfully initialized!${CL}"
echo -e "${INFO}${YW} Containernaam/hostname:${CL} ${GN}$HN${CL}"
echo -e "${INFO}${YW} De container gebruikt DHCP voor zijn IP-adres.${CL}"
echo -e "${INFO}${YW} Het IP-adres wordt getoond in:${CL}"
echo -e "${TAB}${NETWORK}${GN}- Proxmox 'Summary / Algemene informatie' (Description)${CL}"
echo -e "${TAB}${NETWORK}${GN}- /etc/motd binnen de container${CL}"
echo
echo -e "${INFO}${YW} Root-wachtwoord van de container:${CL} ${GN}$ROOT_PW${CL}"
