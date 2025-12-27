#!/usr/bin/env bash
set -euo pipefail

#############################################
# CONFIG FIXA (PODE FICAR NO GIT)
#############################################
REPO_URL="https://github.com/anaidisonsilva/cadatrodeconvenios.git"
BRANCH="main"

APP_NAME="gestao_convenios"
APP_DIR="/www/wwwroot/${APP_NAME}"
DOMAIN="convenios.anaidison.com.br"

DJANGO_SETTINGS_MODULE="core.settings"
WSGI_MODULE="core.wsgi:application"

DB_NAME="convenios_db"
DB_USER="gestao_user"
DB_HOST="127.0.0.1"
DB_PORT="5432"

GUNICORN_BIND="127.0.0.1:8000"
GUNICORN_WORKERS="3"
GUNICORN_TIMEOUT="120"

#############################################
# FUNÇÕES
#############################################
msg() { echo -e "\n==> $1"; }

require_root() {
  if [ "$(id -u)" -ne 0 ]; then
    echo "❌ Rode como root (sudo)."
    exit 1
  fi
}

gen_secret_key() {
  python3 - <<'PY'
import secrets
print(secrets.token_urlsafe(48))
PY
}

#############################################
# EXECUÇÃO
#############################################
require_root

msg "🔐 Informe a senha do banco PostgreSQL (não será exibida)"
read -s -p "Senha do banco: " DB_PASS
echo
read -s -p "Confirme a senha: " DB_PASS_CONFIRM
echo

if [ "$DB_PASS" != "$DB_PASS_CONFIRM" ]; then
  echo "❌ As senhas não conferem."
  exit 1
fi

msg "1/10 Atualizando sistema e instalando dependências..."
apt update
apt install -y \
  git nginx \
  python3 python3-venv python3-pip \
  postgresql postgresql-contrib \
  build-essential libpq-dev \
  ca-certificates openssl

msg "2/10 Instalando dependências nativas do WeasyPrint..."
apt install -y \
  libcairo2 libpango-1.0-0 libpangocairo-1.0-0 libgdk-pixbuf2.0-0 \
  libffi-dev shared-mime-info \
  fonts-dejavu-core fonts-liberation

msg "3/10 Criando diretório do app..."
mkdir -p "$APP_DIR"
cd "$APP_DIR"

msg "4/10 Clonando/atualizando repositório..."
if [ ! -d ".git" ]; then
  git clone -b "$BRANCH" "$REPO_URL" .
else
  git fetch origin
  git reset --hard "origin/${BRANCH}"
fi

msg "5/10 Criando .env (se não existir)..."
if [ ! -f ".env" ]; then
  SECRET_KEY="$(gen_secret_key)"
  cat > ".env" <<EOF
DEBUG=False
SECRET_KEY=${SECRET_KEY}
ALLOWED_HOSTS=${DOMAIN},127.0.0.1,localhost

DB_NAME=${DB_NAME}
DB_USER=${DB_USER}
DB_PASSWORD=${DB_PASS}
DB_HOST=${DB_HOST}
DB_PORT=${DB_PORT}
EOF
  chmod 600 .env
else
  echo "   - .env já existe (mantendo)."
fi

msg "6/10 Criando venv e atualizando pip..."
python3 -m venv .venv
source .venv/bin/activate
python -m pip install --upgrade pip setuptools wheel

msg "7/10 Instalando dependências Python em etapas..."
pip install "Django>=4.2,<6"
pip install psycopg-binary
pip install django-filter python-dotenv
pip install pillow numpy matplotlib
pip install weasyprint

if [ -f "requirements.txt" ]; then
  echo "   - Instalando requirements.txt (tolerante a erro)..."
  pip install -r requirements.txt -i https://pypi.org/simple || true
fi

msg "8/10 Criando usuário e banco no PostgreSQL (se não existir)..."
sudo -u postgres psql <<SQL
DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '${DB_USER}') THEN
    CREATE ROLE ${DB_USER} LOGIN PASSWORD '${DB_PASS}';
  END IF;
END
\$\$;

DO \$\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_database WHERE datname = '${DB_NAME}') THEN
    CREATE DATABASE ${DB_NAME} OWNER ${DB_USER};
  END IF;
END
\$\$;

GRANT ALL PRIVILEGES ON DATABASE ${DB_NAME} TO ${DB_USER};
SQL

msg "9/10 Rodando migrate e collectstatic..."
mkdir -p static staticfiles media

export DJANGO_SETTINGS_MODULE="$DJANGO_SETTINGS_MODULE"
python manage.py migrate
python manage.py collectstatic --noinput || true

msg "10/10 Configurando Gunicorn e Nginx..."
cat > "/etc/systemd/system/${APP_NAME}.service" <<EOF
[Unit]
Description=${APP_NAME} (Gunicorn)
After=network.target

[Service]
User=www-data
Group=www-data
WorkingDirectory=${APP_DIR}
Environment="DJANGO_SETTINGS_MODULE=${DJANGO_SETTINGS_MODULE}"
EnvironmentFile=${APP_DIR}/.env
ExecStart=${APP_DIR}/.venv/bin/gunicorn ${WSGI_MODULE} --bind ${GUNICORN_BIND} --workers ${GUNICORN_WORKERS} --timeout ${GUNICORN_TIMEOUT}
Restart=always

[Install]
WantedBy=multi-user.target
EOF

cat > "/etc/nginx/sites-available/${APP_NAME}" <<EOF
server {
    listen 80;
    server_name ${DOMAIN};

    location /static/ {
        alias ${APP_DIR}/staticfiles/;
    }

    location /media/ {
        alias ${APP_DIR}/media/;
    }

    location / {
        proxy_pass http://${GUNICORN_BIND};
        proxy_set_header Host \$host;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
    }
}
EOF

rm -f /etc/nginx/sites-enabled/default || true
ln -sf /etc/nginx/sites-available/${APP_NAME} /etc/nginx/sites-enabled/${APP_NAME}

nginx -t

chown -R www-data:www-data "$APP_DIR"
chmod -R 750 "$APP_DIR"

systemctl daemon-reload
systemctl enable --now "${APP_NAME}"
systemctl restart nginx

msg "✅ DEPLOY FINALIZADO COM SUCESSO!"
echo "🌐 Acesse: http://${DOMAIN}"
echo "📄 Logs: journalctl -u ${APP_NAME} -f"
