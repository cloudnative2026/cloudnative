#!/usr/bin/env bash

docker stop mailpit || true
docker rm mailpit || true

docker run -d \
  --name mailpit \
  --restart unless-stopped \
  -p 127.0.0.1:8025:8025 \
  -p 127.0.0.1:1025:1025 \
  -e MP_DATABASE=/data/mailpit.db \
  -v mailpit_data:/data \
  axllent/mailpit:v1.27.4
