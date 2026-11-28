#!/bin/bash
set -euxo pipefail

dnf install -y nginx

TOKEN=$(curl -sX PUT http://169.254.169.254/latest/api/token -H "X-aws-ec2-metadata-token-ttl-seconds: 300")
INSTANCE_ID=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/instance-id)

cat > /etc/nginx/conf.d/canary.conf <<EOF
server {
    listen 80 default_server;
    server_name _;

    location = /healthz {
        access_log off;
        return 200 "ok\n";
    }

    # Fault injection for rollback tests.
    location = /boom {
        default_type text/plain;
        return 500 "boom from ${version}\n";
    }

    location / {
        default_type text/plain;
        add_header X-App-Version ${version} always;
        return 200 "version=${version} instance=$INSTANCE_ID\n";
    }
}
EOF

nginx -t
systemctl enable --now nginx
