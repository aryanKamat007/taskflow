
#!/usr/bin/env bash
set -Eeuo pipefail

# Usage: deploy.sh <extracted-package-directory> <commit-sha>

PACKAGE_DIR="${1:?Package directory is required}"
COMMIT_SHA="${2:?Commit SHA is required}"

# Only accept a Git commit SHA (40 hexadecimal characters).
if [[ ! "$COMMIT_SHA" =~ ^[a-fA-F0-9]{40}$ ]]; then
    echo "ERROR: Invalid commit SHA."
    exit 1
fi

APP_DIR="/var/www/taskflow"
RELEASES_DIR="$APP_DIR/releases"
RELEASE_DIR="$RELEASES_DIR/$COMMIT_SHA"
CURRENT_LINK="$APP_DIR/current"
PREVIOUS_RELEASE="$(readlink -f "$CURRENT_LINK" 2>/dev/null || true)"


echo "Starting TaskFlow deployment: $COMMIT_SHA"

# Validate deployment package
if [[ ! -f "$PACKAGE_DIR/server/package.json" ||
      ! -f "$PACKAGE_DIR/server/package-lock.json" ||
      ! -f "$PACKAGE_DIR/client/dist/index.html" ]]; then
    echo "ERROR: Deployment package is incomplete."
    exit 1
fi

# Prepare release directory
mkdir -p "$RELEASES_DIR"
rm -rf "$RELEASE_DIR"
mkdir -p "$RELEASE_DIR"

cp -a "$PACKAGE_DIR/client" "$RELEASE_DIR/"
cp -a "$PACKAGE_DIR/server" "$RELEASE_DIR/"

chown -R ubuntu:ubuntu "$RELEASE_DIR"

# Install production dependencies
echo "Installing backend dependencies..."
runuser -u ubuntu -- npm ci \
    --omit=dev \
    --prefix "$RELEASE_DIR/server"

# Configure systemd
cat > /etc/systemd/system/taskflow.service <<'EOF'
[Unit]
Description=TaskFlow Node.js Backend
After=network.target

[Service]
Type=simple
User=ubuntu
WorkingDirectory=/var/www/taskflow/current/server
EnvironmentFile=/etc/taskflow/taskflow.env
ExecStart=/usr/bin/node src/server.js
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

# Configure Nginx
cat > /etc/nginx/sites-available/taskflow <<'EOF'
server {
    listen 80;
    listen [::]:80;

    server_name _;

    root /var/www/taskflow/current/client/dist;
    index index.html;

    location / {
        try_files $uri $uri/ /index.html;
    }

    location /api/ {
        proxy_pass http://127.0.0.1:5000;
        proxy_http_version 1.1;

        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
EOF

ln -sfn /etc/nginx/sites-available/taskflow /etc/nginx/sites-enabled/taskflow
rm -f /etc/nginx/sites-enabled/default

# Validate configuration before switching releases
systemctl daemon-reload
nginx -t

# Rollback helper
rollback() {
    echo "ERROR: Deployment failed. Attempting rollback..."

    if [[ -n "$PREVIOUS_RELEASE" && -d "$PREVIOUS_RELEASE" ]]; then
        ln -sfn "$PREVIOUS_RELEASE" "$APP_DIR/current-new"
        mv -Tf "$APP_DIR/current-new" "$CURRENT_LINK"

        systemctl restart taskflow || true
        systemctl reload nginx || true

        echo "Rollback completed."
    else
        echo "No previous release available."
        systemctl stop taskflow || true
    fi
}

# Start application
systemctl enable taskflow

# Switch active release
ln -sfn "$RELEASE_DIR" "$APP_DIR/current-new"
mv -Tf "$APP_DIR/current-new" "$CURRENT_LINK"



if ! systemctl restart taskflow; then
    rollback
    exit 1
fi

if ! systemctl reload nginx; then
    rollback
    exit 1
fi

# Verify backend health
echo "Checking application health..."

HEALTHY=false

for attempt in {1..30}; do
    if curl --fail --silent http://127.0.0.1:5000/api/v1/health >/dev/null; then
        HEALTHY=true
        break
    fi

    echo "Waiting for backend... ($attempt/30)"
    sleep 5
done

if [[ "$HEALTHY" != "true" ]]; then
    rollback
    exit 1
fi

echo "TaskFlow deployment successful: $COMMIT_SHA"
