#!/bin/bash
set -euxo pipefail

dnf install -y nginx

TOKEN=$(curl -sX PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 300")
INSTANCE_ID=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/instance-id)

# The "app version" lives in one include file; set-version.sh is the in-place upgrade.
cat > /usr/local/bin/set-version.sh <<'EOF'
#!/bin/bash
set -euo pipefail
v="$1"
[[ "$v" =~ ^v[0-9]+$ ]] || { echo "bad version: $v" >&2; exit 1; }
echo "set \$app_version $v;" > /etc/nginx/app_version.conf
nginx -t
systemctl reload nginx
echo "now serving $v"
EOF
chmod 755 /usr/local/bin/set-version.sh

echo 'set $app_version ${initial_version};' > /etc/nginx/app_version.conf

cat > /etc/nginx/conf.d/canary.conf <<EOF
server {
    listen 80 default_server;
    server_name _;

    include /etc/nginx/app_version.conf;

    location = /healthz {
        access_log off;
        return 200 "ok\n";
    }

    # Fault injection for rollback tests.
    location = /boom {
        default_type text/plain;
        return 500 "boom from \$app_version\n";
    }

    location / {
        default_type text/plain;
        add_header X-App-Version \$app_version always;
        return 200 "version=\$app_version instance=$INSTANCE_ID\n";
    }
}
EOF

nginx -t
systemctl enable --now nginx
