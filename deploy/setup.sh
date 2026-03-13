#!/bin/bash
# Deploy askidiot on Ubuntu EC2 (t4g.micro ARM or t3.micro x86)
# Run as root or with sudo from the project directory
set -e

APP_DIR="/opt/askidiot"

echo "--- installing system deps ---"
apt update && apt install -y python3 python3-venv sqlite3

echo "--- creating app user ---"
useradd -m -s /bin/bash askidiot 2>/dev/null || true

echo "--- deploying app ---"
mkdir -p $APP_DIR
cp -r server frontend cli.py requirements.txt run.sh $APP_DIR/
chown -R askidiot:askidiot $APP_DIR

echo "--- creating venv ---"
sudo -u askidiot bash -c "
  cd $APP_DIR
  python3 -m venv venv
  source venv/bin/activate
  pip install -q -r requirements.txt
"

echo "--- setting up .env ---"
if [ ! -f $APP_DIR/.env ]; then
  ADMIN_TOKEN=$(python3 -c "import secrets; print(secrets.token_urlsafe(32))")
  cat > $APP_DIR/.env <<EOF
PORT=3000
DB_PATH=$APP_DIR/askidiot.db
ADMIN_TOKEN=$ADMIN_TOKEN
EOF
  chown askidiot:askidiot $APP_DIR/.env
  chmod 600 $APP_DIR/.env
  echo "Generated .env with ADMIN_TOKEN=$ADMIN_TOKEN"
  echo "SAVE THIS TOKEN — you need it for admin API calls."
fi

echo "--- installing systemd service ---"
cat > /etc/systemd/system/askidiot.service <<EOF
[Unit]
Description=askidiot
After=network.target

[Service]
Type=simple
User=askidiot
WorkingDirectory=$APP_DIR
EnvironmentFile=$APP_DIR/.env
ExecStart=$APP_DIR/venv/bin/uvicorn server.index:app --host 127.0.0.1 --port 3000
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable askidiot
systemctl restart askidiot

echo "--- done ---"
echo "askidiot running on 127.0.0.1:3000"
echo "Point Cloudflare proxy to this server's public IP on port 80/443."
echo ""
echo "Next steps:"
echo "  1. Install caddy or nginx to reverse proxy 443 -> 3000"
echo "  2. Create an API key: cd $APP_DIR && source venv/bin/activate && python cli.py create-key 'my-bot'"
