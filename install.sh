#!/usr/bin/env bash
set -euo pipefail

# ===========================
# CONFIG (EDITE AQUI)
# ===========================
APP_NAME="gestao_convenios"
APP_DIR="/www/wwwroot/${APP_NAME}"
DOMAIN="convenios.anaidison.com.br"     # pode trocar depois
REPO_URL="https://github.com/anaidisonsilva/cadatrodeconvenios.git"  # <-- MUITO IMPORTANTE
BRANCH="main"

DB_NAME="convenios_db"
DB_USER="gestao_user"
DB_HOST="127.0.0.1"
DB_PORT="5432"

DJANGO_SETTINGS_FILE="core/settings.py" # caminho relativo dentro do repo do sistema
WSGI_MODULE="core.wsgi:application"

# Porta interna do Gunicorn
GUNICORN_BIND="127.0.0.1:8001"

# ===========================
# Helpers
# ===========================
log() { echo -e "\n==> $1"; }

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    echo "❌ Rode como root: sudo ./install.sh"
    exit 1
  fi
}

ask_db_password() {
  log "🔐 Digite a senha do banco PostgreSQL (não aparece na tela)"
  while true; do
    read -rsp "Senha do banco: " DB_PASSWORD; echo
    read -rsp "Confirme a senha: " DB_PASSWORD2; echo
    if [[ "$DB_PASSWORD" == "$DB_PASSWORD2" && -n "$DB_PASSWORD" ]]; then
      export DB_PASSWORD
      break
    fi
    echo "❌ Senhas não conferem (ou vazia). Tente novamente."
  done
}

install_apt_deps() {
  log "1/12 Atualizando sistema e instalando dependências..."
  apt update -y
  apt install -y \
    git curl ca-certificates openssl \
    python3 python3-venv python3-pip python3-dev build-essential \
    nginx \
    postgresql postgresql-contrib \
    libpq-dev \
    pkg-config \
    fonts-dejavu-core fonts-liberation \
    libcairo2 libpango-1.0-0 libpangocairo-1.0-0 libgdk-pixbuf2.0-0 \
    libffi-dev shared-mime-info
}

ensure_postgres_running() {
  log "2/12 Garantindo PostgreSQL ativo..."
  systemctl enable postgresql >/dev/null 2>&1 || true
  systemctl restart postgresql
}

create_app_dir() {
  log "3/12 Criando diretório do app..."
  mkdir -p "$APP_DIR"
}

clone_or_update_repo() {
  log "4/12 Clonando/atualizando repositório do sistema (público)..."

  if [[ "$REPO_URL" == "COLE_AQUI_O_REPO_DO_SEU_SISTEMA_DJANGO" ]]; then
    echo "❌ Você não configurou o REPO_URL do seu sistema Django."
    echo "Edite o install.sh e coloque o link do seu repositório do projeto."
    exit 1
  fi

  if [[ -d "$APP_DIR/.git" ]]; then
    cd "$APP_DIR"
    git fetch --all
    git reset --hard "origin/${BRANCH}"
  else
    rm -rf "$APP_DIR"/*
    git clone -b "$BRANCH" "$REPO_URL" "$APP_DIR"
    cd "$APP_DIR"
  fi
}

create_env_file() {
  log "5/12 Criando .env (se não existir)..."
  cd "$APP_DIR"

  if [[ ! -f ".env" ]]; then
    cat > .env <<EOF
DEBUG=False
SECRET_KEY=$(openssl rand -hex 32)
ALLOWED_HOSTS=${DOMAIN},127.0.0.1,localhost

DB_NAME=${DB_NAME}
DB_USER=${DB_USER}
DB_PASSWORD=${DB_PASSWORD}
DB_HOST=${DB_HOST}
DB_PORT=${DB_PORT}
EOF
    echo "   - .env criado em $APP_DIR/.env"
  else
    echo "   - .env já existe (não alterei)."
  fi
}

create_venv_and_install_python_deps() {
  log "6/12 Criando venv e atualizando pip..."
  cd "$APP_DIR"

  if [[ ! -d ".venv" ]]; then
    python3 -m venv .venv
  fi

  # shellcheck disable=SC1091
  source .venv/bin/activate

  pip install --upgrade pip setuptools wheel

  log "7/12 Instalando dependências Python..."
  # Django compatível com Python 3.8 (Ubuntu 20.04)
  pip install "Django>=4.2,<5.0"

  # Gunicorn
  pip install "gunicorn==23.0.0"

  # Driver PostgreSQL (resolve seu erro de psycopg/psycopg2)
  pip install "psycopg2-binary==2.9.9"

  # libs do projeto
  pip install "python-dotenv==1.0.1" "django-filter==24.3" "pillow==10.4.0"
  pip install "matplotlib==3.7.5" "numpy==1.24.4"
  pip install "weasyprint==61.2"

  # Se existir requirements.txt, instala também (sem travar tudo caso dê conflito)
  if [[ -f "requirements.txt" ]]; then
    log "   - Encontrado requirements.txt: tentando instalar (tolerante a erro)..."
    pip install -r requirements.txt || true
  fi
}

ensure_static_root_in_settings() {
  log "8/12 Garantindo STATIC_ROOT no settings.py..."
  cd "$APP_DIR"

  if [[ ! -f "$DJANGO_SETTINGS_FILE" ]]; then
    echo "⚠️ Não achei $DJANGO_SETTINGS_FILE. Pulei ajuste STATIC_ROOT."
    return
  fi

  # adiciona STATIC_ROOT se não existir
  if ! grep -q "^STATIC_ROOT" "$DJANGO_SETTINGS_FILE"; then
    cat >> "$DJANGO_SETTINGS_FILE" <<'EOF'

# ====== Static root (produção) ======
# Necessário para collectstatic funcionar em produção
STATIC_ROOT = BASE_DIR / "staticfiles"
EOF
    echo "   - STATIC_ROOT adicionado."
  else
    echo "   - STATIC_ROOT já existe."
  fi
}

create_db_and_user() {
  log "9/12 Criando usuário e banco no PostgreSQL (do jeito certo)..."

  # cria usuário (role) se não existir
  sudo -u postgres psql -v ON_ERROR_STOP=1 <<EOF
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = '${DB_USER}') THEN
    CREATE ROLE ${DB_USER} LOGIN PASSWORD '${DB_PASSWORD}';
  END IF;
END
\$\$;
EOF

  # cria banco se não existir (NÃO pode ser dentro de DO)
  if ! sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='${DB_NAME}'" | grep -q 1; then
    sudo -u postgres createdb -O "${DB_USER}" "${DB_NAME}"
    echo "   - Banco ${DB_NAME} criado."
  else
    echo "   - Banco ${DB_NAME} já existe."
  fi

  # garante privilégios
  sudo -u postgres psql -v ON_ERROR_STOP=1 <<EOF
GRANT ALL PRIVILEGES ON DATABASE ${DB_NAME} TO ${DB_USER};
EOF
}

run_django_commands() {
  log "10/12 Rodando migrate e collectstatic..."
  cd "$APP_DIR"
  # shellcheck disable=SC1091
  source .venv/bin/activate

  python manage.py migrate
  python manage.py collectstatic --noinput
}

setup_systemd_gunicorn() {
  log "11/12 Criando service do Gunicorn..."
  cd "$APP_DIR"

  # Cria usuário de serviço (opcional). Se já existir, ok.
  id -u www-data >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin www-data || true

  cat > "/etc/systemd/system/${APP_NAME}.service" <<EOF
[Unit]
Description=Gunicorn for ${APP_NAME}
After=network.target postgresql.service

[Service]
User=www-data
Group=www-data
WorkingDirectory=${APP_DIR}
EnvironmentFile=${APP_DIR}/.env
ExecStart=${APP_DIR}/.venv/bin/gunicorn --workers 3 --bind ${GUNICORN_BIND} ${WSGI_MODULE}
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable "${APP_NAME}.service" >/dev/null 2>&1 || true
  systemctl restart "${APP_NAME}.service"
}

setup_nginx() {
  log "12/12 Configurando Nginx..."
  cat > "/etc/nginx/sites-available/${APP_NAME}" <<EOF
server {
    listen 80;
    server_name ${DOMAIN};

    client_max_body_size 25M;

    location /static/ {
        alias ${APP_DIR}/staticfiles/;
        expires 30d;
        add_header Cache-Control "public";
    }

    location / {
        proxy_pass http://${GUNICORN_BIND};
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF

  ln -sf "/etc/nginx/sites-available/${APP_NAME}" "/etc/nginx/sites-enabled/${APP_NAME}"
  rm -f /etc/nginx/sites-enabled/default || true

  nginx -t
  systemctl restart nginx

  # Se UFW estiver ativo, libera Nginx
  if command -v ufw >/dev/null 2>&1; then
    if ufw status | grep -q "Status: active"; then
      ufw allow 'Nginx Full' || true
    fi
  fi
}

final_message() {
  log "✅ INSTALAÇÃO FINALIZADA"
  echo "App:       ${APP_DIR}"
  echo "Serviço:   systemctl status ${APP_NAME}.service"
  echo "Logs:      journalctl -u ${APP_NAME}.service -f"
  echo "Nginx:     systemctl status nginx"
  echo "Acesso:    http://${DOMAIN}  (ou use o IP se ainda não apontou o domínio)"
  echo ""
  echo "Se quiser testar sem nginx (debug):"
  echo "  cd ${APP_DIR} && source .venv/bin/activate && python manage.py runserver 0.0.0.0:8000"
}

main() {
  require_root
  ask_db_password
  install_apt_deps
  ensure_postgres_running
  create_app_dir
  clone_or_update_repo
  create_env_file
  create_venv_and_install_python_deps
  ensure_static_root_in_settings
  create_db_and_user
  run_django_commands
  setup_systemd_gunicorn
  setup_nginx
  final_message
}

main "$@"
