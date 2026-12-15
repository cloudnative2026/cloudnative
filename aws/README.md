# Deploying Pedidos360 on an AWS Academy Learner Lab

Target layout: four machines plus API Gateway, all in the lab's default VPC in `us-east-1`.

```
 Browser ── https://cloudnative2026.github.io  (frontend stays on GitHub Pages)
    │  HTTPS + Entra ID bearer token
    ▼
 API Gateway (HTTP API, $default stage, no CORS config, no authorizer)
    ANY /api/v1/catalog        /api/v1/catalog/{proxy+}        → http://<APP_EIP>:8080
    ANY /api/v1/orders         /api/v1/orders/{proxy+}         → http://<APP_EIP>:8081
    ANY /api/v1/notifications  /api/v1/notifications/{proxy+}  → http://<APP_EIP>:8082
    ANY /api/v1/bff            /api/v1/bff/{proxy+}            → http://<APP_EIP>:8085
    │
    ▼
 ┌──────────── EC2 "app" (t3.large, Elastic IP) ────────────┐
 │ ms-catalog  ms-orders  ms-notifications  ms-bff           │
 │ ms-audit  ms-report  (host-only)   mailpit (host-only)    │
 │ one Docker network: services call each other by name      │
 └──────┬──────────────────────┬────────────────────┬────────┘
        │ 3306                 │ 5672               │ 9092/9094/9096  (private IPs)
        ▼                      ▼                    ▼
 RDS MySQL 8.4          EC2 "rabbitmq"         EC2 "kafka"
 (db.t3.micro,          (t3.small)             (t3.medium, 3 KRaft nodes)
  not public)
```

Files in this folder:

| File | Goes to | Purpose |
|---|---|---|
| `compose.app.yml` + `app.env.example` | app host, `~/pedidos360/` | the six services + Mailpit, pulled from ECR |
| `compose.rabbitmq.yml` | rabbitmq host, `~/rabbitmq/` | RabbitMQ with the management UI |
| `compose.kafka.yml` | kafka host, `~/kafka/` | three-node Kafka cluster (KRaft) |

The commands below use placeholders; write the real values down as you go:

| Placeholder | Where you get it |
|---|---|
| `<ACCOUNT_ID>` | Learner Lab → AWS Details, or `aws sts get-caller-identity` |
| `<APP_EIP>` | Elastic IP of the app host (step 4) |
| `<RABBIT_PRIVATE_IP>`, `<KAFKA_PRIVATE_IP>` | EC2 → instance → *Private IPv4 address* |
| `<RABBIT_PUBLIC_IP>`, `<KAFKA_PUBLIC_IP>` | EC2 → instance → *Public IPv4 address* (SSH only; changes on every restart) |
| `<RDS_ENDPOINT>` | RDS → Databases → `pedidos360-db` → Connectivity |
| `<API_URL>` | API Gateway invoke URL (step 8) |

---

## 0. Learner Lab rules that shape this setup

- **Region is `us-east-1`.** Create everything there.
- **You cannot create IAM roles.** Use the existing **`LabInstanceProfile`** on EC2 (it carries `LabRole`, which can pull from ECR). Anything that wants to create a role (RDS *Enhanced Monitoring*, the EC2 "create new role" option) will fail — turn it off.
- **Allowed sizes are nano → large.** `t3.large` is the biggest app host you can get.
- **The session lasts ~4 h.** When it ends the lab stops your instances. On the next session the **public IPs change, private IPs do not**. That is why:
  - brokers and the database are addressed by **private IP / RDS endpoint**,
  - the app host gets an **Elastic IP**, so API Gateway's integrations keep working.
- **AWS keys change every session.** The GitHub secrets `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and `AWS_SESSION_TOKEN` have to be refreshed each time (Learner Lab → AWS Details → AWS CLI → Show).
- **The SSH key is `vockey`.** Download it from AWS Details → *Download PEM* (`labsuser.pem`), then `chmod 400 labsuser.pem`.
- Rough cost while running: about US$0.17/h in total (t3.large + t3.medium + t3.small + db.t3.micro + EIP). Stop the lab when you are not using it.

---

## 1. Security groups

EC2 → Security Groups → *Create security group*, VPC = default. Create them in this order, because later groups reference `sg-app`.

**`sg-app`** (microservices host)

| Type | Port | Source | Why |
|---|---|---|---|
| SSH | 22 | My IP | your SSH. Use `0.0.0.0/0` instead if GitHub Actions deploys over SSH (runner IPs are not fixed) |
| Custom TCP | 8080-8082 | `0.0.0.0/0` | API Gateway → catalog, orders, notifications |
| Custom TCP | 8085 | `0.0.0.0/0` | API Gateway → bff |

API Gateway's public integrations come from AWS-owned addresses that a security group cannot name, hence `0.0.0.0/0`. Every one of these endpoints still requires a valid Entra ID token. ms-audit, ms-report and Mailpit are bound to `127.0.0.1` on the host, so they are not exposed even though the group allows other ports.

**`sg-rabbitmq`**

| Type | Port | Source |
|---|---|---|
| SSH | 22 | My IP |
| Custom TCP | 5672 | `sg-app` |
| Custom TCP | 15672 | My IP (management UI) |

**`sg-kafka`**

| Type | Port | Source |
|---|---|---|
| SSH | 22 | My IP |
| Custom TCP | 9092 | `sg-app` |
| Custom TCP | 9094 | `sg-app` |
| Custom TCP | 9096 | `sg-app` |

**`sg-rds`**

| Type | Port | Source |
|---|---|---|
| MYSQL/Aurora | 3306 | `sg-app` |

Leave outbound as *All traffic*: the services must reach `login.microsoftonline.com` to validate tokens and ECR to pull images.

---

## 2. RDS MySQL

RDS → *Create database*:

1. **Standard create**, engine **MySQL**, version **8.4.x** (same major as `compose.yml` locally).
2. Template **Free tier** (or *Dev/Test* → Single-AZ).
3. DB instance identifier `pedidos360-db`, master username `admin`, **Self managed** password. Write it down.
4. Instance class **db.t3.micro**. Storage gp3, 20 GiB, untick *storage autoscaling*.
5. Connectivity: *Don't connect to an EC2 compute resource*, VPC default, **Public access: No**, security group **`sg-rds`** only (remove `default`).
6. Monitoring: **untick Enhanced Monitoring** (the lab cannot create its role). Performance Insights off.
7. Additional configuration: leave *Initial database name* empty, untick *Deletion protection*.
8. Create. It takes ~10 minutes; continue meanwhile.

No SQL script is needed: each service connects with `createDatabaseIfNotExist=true`, so with the master user `catalog_db`, `orders_db`, `audit_db` and `report_db` are created on first start, and Liquibase creates the tables (plus the `demo` seed data).

---

## 3. Launch the three EC2 instances

EC2 → *Launch instances*, three times, with these common settings:

- AMI: **Amazon Linux 2023** (x86_64). The user is `ec2-user`, as the existing workflows expect.
- Key pair: **vockey**.
- Network: default VPC, any subnet, *Auto-assign public IP*: Enable.
- Advanced details → **IAM instance profile: `LabInstanceProfile`**.
- Advanced details → **User data**: paste this (installs Docker and the Compose plugin on first boot):

```bash
#!/bin/bash
dnf install -y docker
systemctl enable --now docker
usermod -aG docker ec2-user
mkdir -p /usr/local/lib/docker/cli-plugins
curl -fsSL https://github.com/docker/compose/releases/latest/download/docker-compose-linux-x86_64 \
  -o /usr/local/lib/docker/cli-plugins/docker-compose
chmod +x /usr/local/lib/docker/cli-plugins/docker-compose
```

| Name | Type | Disk | Security group |
|---|---|---|---|
| `pedidos360-app` | **t3.large** (8 GiB: six JVMs capped at 768 MiB each) | 20 GiB gp3 | `sg-app` |
| `pedidos360-rabbitmq` | t3.small (t3.micro also works) | 8 GiB | `sg-rabbitmq` |
| `pedidos360-kafka` | **t3.medium** (4 GiB: three brokers with a 384 MiB heap each do not fit in a t3.small's 2 GiB) | 10 GiB | `sg-kafka` |

When each is *Running* and passes its status checks, SSH in and confirm Docker:

```bash
ssh -i labsuser.pem ec2-user@<PUBLIC_IP>
```

```bash
docker compose version
```

If `docker` says *permission denied*, log out and back in (the group change applies to new sessions). If the command is missing, user data is still running: wait a minute, or read `/var/log/cloud-init-output.log`.

---

## 4. Elastic IP for the app host

EC2 → Elastic IPs → *Allocate Elastic IP address* → *Allocate*. Then *Actions → Associate* → instance `pedidos360-app`. This address is `<APP_EIP>` from now on; it survives lab restarts. (Reconnect SSH using it: the old public IP is gone.)

---

## 5. RabbitMQ host

From your laptop, in this repo:

```bash
ssh -i labsuser.pem ec2-user@<RABBIT_PUBLIC_IP> mkdir -p rabbitmq
```

```bash
scp -i labsuser.pem aws/compose.rabbitmq.yml ec2-user@<RABBIT_PUBLIC_IP>:rabbitmq/
```

On the rabbitmq host:

```bash
cd ~/rabbitmq
printf 'RABBITMQ_USERNAME=admin\nRABBITMQ_PASSWORD=<choose-a-password>\n' > .env
docker compose -f compose.rabbitmq.yml up -d
docker compose -f compose.rabbitmq.yml logs -f   # wait for "Server startup complete", then Ctrl+C
```

Management UI: `http://<RABBIT_PUBLIC_IP>:15672` (admin / your password). The exchange, queues and DLQs appear once ms-orders and ms-notifications start.

---

## 6. Kafka host

```bash
ssh -i labsuser.pem ec2-user@<KAFKA_PUBLIC_IP> mkdir -p kafka
```

```bash
scp -i labsuser.pem aws/compose.kafka.yml ec2-user@<KAFKA_PUBLIC_IP>:kafka/
```

On the kafka host. It runs three brokers (`kafka-1`, `kafka-2`, `kafka-3`) on ports 9092, 9094 and 9096. Each must **advertise the instance's private IP**: clients first connect to the bootstrap address and then use whatever the brokers advertise, so `localhost` or the public IP would break the app host. The brokers reach each other by container name.

```bash
cd ~/kafka
TOKEN=$(curl -sX PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')
echo "KAFKA_HOST=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/local-ipv4)" > .env
cat .env          # this value is <KAFKA_PRIVATE_IP>
docker compose -f compose.kafka.yml up -d
docker compose -f compose.kafka.yml ps   # wait until the three are Up
docker exec kafka-1 /opt/kafka/bin/kafka-metadata-quorum.sh --bootstrap-server kafka-1:29092 describe --status   # CurrentVoters lists ids 1, 2, 3
docker exec kafka-1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka-1:29092 --list   # empty list = cluster is up
```

Topics are not auto-created (`KAFKA_AUTO_CREATE_TOPICS_ENABLE=false`, same as local). ms-orders creates `orders.events` and `audit.timeline`; ms-audit and ms-report create their `*.DLT` topics, all with replication factor 3 and `min.insync.replicas=2`, so one broker can be down without losing writes.

---

## 7. Container images in ECR

The app host pulls `<ACCOUNT_ID>.dkr.ecr.us-east-1.amazonaws.com/<service>:latest` for `ms-catalog`, `ms-orders`, `ms-notifications`, `ms-audit`, `ms-report`, `ms-bff`.

**Option A: push from your laptop (fastest for the first deploy).** Put the lab's credentials in `~/.aws/credentials` (AWS Details → AWS CLI → Show → copy into the `[default]` profile), then from this repo's root:

```bash
REGISTRY=<ACCOUNT_ID>.dkr.ecr.us-east-1.amazonaws.com
aws ecr get-login-password --region us-east-1 | docker login --username AWS --password-stdin "$REGISTRY"
for s in ms-catalog ms-orders ms-notifications ms-audit ms-report ms-bff; do
  aws ecr describe-repositories --repository-names "$s" --region us-east-1 >/dev/null 2>&1 \
    || aws ecr create-repository --repository-name "$s" --region us-east-1 >/dev/null
  docker build --platform linux/amd64 -t "$REGISTRY/$s:latest" "./$s"
  docker push "$REGISTRY/$s:latest"
done
```

(`--platform linux/amd64` matters only on Apple Silicon; the t3 instances are x86_64.)

**Option B: the GitHub Actions workflows** in each service repo already build and push to ECR. Update their secrets and deploy step first (section 11), then run each one with *Run workflow*.

---

## 8. App host: start the microservices

From your laptop:

```bash
ssh -i labsuser.pem ec2-user@<APP_EIP> mkdir -p pedidos360
```

```bash
scp -i labsuser.pem aws/compose.app.yml aws/app.env.example ec2-user@<APP_EIP>:pedidos360/
```

On the app host:

```bash
cd ~/pedidos360
cp app.env.example .env
nano .env      # fill ECR_REGISTRY, DB_*, RABBITMQ_*, KAFKA_HOST with the values from steps 2, 5, 6
```

Check RDS is *Available* and RabbitMQ and the three Kafka brokers are reachable before starting:

```bash
timeout 3 bash -c "</dev/tcp/<RDS_ENDPOINT>/3306"      && echo rds ok
timeout 3 bash -c "</dev/tcp/<RABBIT_PRIVATE_IP>/5672" && echo rabbit ok
for p in 9092 9094 9096; do timeout 3 bash -c "</dev/tcp/<KAFKA_PRIVATE_IP>/$p" && echo kafka $p ok; done
```

Then log in to ECR (no keys needed: `LabInstanceProfile` provides them) and start everything:

```bash
aws ecr get-login-password --region us-east-1 \
  | docker login --username AWS --password-stdin "$(grep ^ECR_REGISTRY .env | cut -d= -f2)"
docker compose -f compose.app.yml pull
docker compose -f compose.app.yml up -d
docker compose -f compose.app.yml ps
```

Every service should answer **401** without a token. That proves it is up, connected to its database/brokers, and validating Entra ID tokens:

```bash
for p in 8080 8081 8082 8083 8084 8085; do
  printf '%s ' $p; curl -s -o /dev/null -w '%{http_code}\n' localhost:$p/api/v1/
done
```

A `000` means the service is still starting (allow ~1 minute) or crashed: `docker compose -f compose.app.yml logs ms-orders`.

Every container has `restart: unless-stopped` and Docker is enabled at boot, so after a lab restart they come back on their own. A service that starts before RDS is available exits and is restarted until it connects.

---

## 9. API Gateway (HTTP API)

An **HTTP API** (not REST API) is enough: it proxies to the app host and costs less to configure. Run this from **AWS CloudShell** or from the **app host** (`LabRole` has API Gateway permissions):

```bash
APP_EIP=<APP_EIP>
API_ID=$(aws apigatewayv2 create-api --name pedidos360 --protocol-type HTTP \
  --region us-east-1 --query ApiId --output text)

for route in catalog:8080 orders:8081 notifications:8082 bff:8085; do
  name=${route%%:*}; port=${route##*:}
  INTEGRATION_ID=$(aws apigatewayv2 create-integration --api-id "$API_ID" --region us-east-1 \
    --integration-type HTTP_PROXY --integration-method ANY \
    --integration-uri "http://$APP_EIP:$port" --payload-format-version 1.0 \
    --request-parameters '{"overwrite:path":"$request.path"}' \
    --query IntegrationId --output text)
  aws apigatewayv2 create-route --api-id "$API_ID" --region us-east-1 \
    --route-key "ANY /api/v1/$name" --target "integrations/$INTEGRATION_ID" >/dev/null
  aws apigatewayv2 create-route --api-id "$API_ID" --region us-east-1 \
    --route-key "ANY /api/v1/$name/{proxy+}" --target "integrations/$INTEGRATION_ID" >/dev/null
done

aws apigatewayv2 create-stage --api-id "$API_ID" --stage-name '$default' --auto-deploy --region us-east-1 >/dev/null
echo "API_URL=https://$API_ID.execute-api.us-east-1.amazonaws.com"
```

What it builds, if you prefer doing it in the console (API Gateway → *Create API* → HTTP API):

- **Four integrations**, type *HTTP URI*, method `ANY`, URL `http://<APP_EIP>:<port>`. On each one, *Parameter mapping* → *All incoming requests* → modify **path**, **Overwrite**, value **`$request.path`**. This forwards the exact request path (e.g. `/api/v1/orders/7/receipt`) and the query string to the service.
- **Eight routes**, `ANY /api/v1/<service>` and `ANY /api/v1/<service>/{proxy+}`, each attached to its service's integration.
- Stage **`$default`** with auto-deploy (no stage name in the URL, matching the frontend's base URL).

Things deliberately **not** configured:

- **CORS:** leave it off. The Spring services already answer preflight requests for `https://cloudnative2026.github.io`. If API Gateway CORS is enabled it answers `OPTIONS` itself and replaces the services' headers.
- **JWT authorizer:** the services validate the Entra ID tokens themselves (and ms-catalog uses a different audience than the rest). An authorizer would also block the unauthenticated `OPTIONS` preflights.
- **Streaming:** HTTP APIs buffer responses and time out at 30 s. ms-notifications already closes each SSE stream after one notification or 10 s, and the frontend reconnects, so toasts still arrive.

---

## 10. Frontend (GitHub Pages)

The frontend reads the API URL at build time from `VITE_API_BASE_URL`, which the Pages workflow takes from the secret `GATEWAY_IP`:

1. In the frontend repo (`cloudnative2026.github.io`) → Settings → Secrets and variables → Actions → set **`GATEWAY_IP`** = `<API_URL>`, **without a trailing slash** (the code appends `/api/v1/...`).
2. Actions → *Deploy static content to Pages* → *Run workflow*.

The Entra ID redirect URI (`https://cloudnative2026.github.io`) and the services' CORS origins already match, so nothing else changes. If you ever delete and recreate the API, its URL changes: repeat this step.

---

## 11. CI/CD: point the existing workflows at the new layout

The service repos' workflows still assume two app hosts (`EC2_HOST` and `EC2_HOST_ANALYTICS`), separate `docker run` commands without a shared network, and calls between services through the gateway. With one host the simplest deploy step is: pull the new image and let Compose recreate that one container. Configuration then lives once in `~/pedidos360/.env` on the host instead of in each repo's secrets.

In each service repo (`ms-catalog`, `ms-orders`, `ms-notifications`, `ms-audit`, `ms-report`, `ms-bff`):

1. Secrets: set `EC2_HOST` to `<APP_EIP>` (every workflow deploys there); `EC2_SSH_KEY` = contents of `labsuser.pem`; refresh `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` / `AWS_SESSION_TOKEN` **every lab session**. `ECR_REGISTRY` = `<ACCOUNT_ID>.dkr.ecr.us-east-1.amazonaws.com`, `ECR_REPO_URL_<SERVICE>` = `$ECR_REGISTRY/<service>`.
2. Replace the `Deploy to EC2` step with this (change `ms-orders` to the repo's service):

```yaml
      - name: Deploy to EC2
        uses: appleboy/ssh-action@v1
        env:
          ECR_REGISTRY: ${{ secrets.ECR_REGISTRY }}
        with:
          host: ${{ secrets.EC2_HOST }}
          username: ec2-user
          key: ${{ secrets.EC2_SSH_KEY }}
          envs: ECR_REGISTRY
          script: |
            set -e
            aws ecr get-login-password --region us-east-1 \
              | docker login --username AWS --password-stdin "$ECR_REGISTRY"
            cd ~/pedidos360
            docker compose -f compose.app.yml pull ms-orders
            docker compose -f compose.app.yml up -d ms-orders
            docker compose -f compose.app.yml ps ms-orders
```

The DB, RabbitMQ, Kafka and `MS_*`/`GATEWAY_*` secrets are no longer used by the deploy step. (This also drops ms-catalog's "Ensuring catalog database exists" step; the database is created by the JDBC URL anyway.)

Deploying over SSH from GitHub requires port 22 on `sg-app` open to `0.0.0.0/0` (see step 1).

---

## 12. End-to-end check

From your laptop:

```bash
API=<API_URL>
curl -s -o /dev/null -w 'catalog %{http_code}\n'        "$API/api/v1/catalog"
curl -s -o /dev/null -w 'orders %{http_code}\n'         "$API/api/v1/orders"
curl -s -o /dev/null -w 'notifications %{http_code}\n'  "$API/api/v1/notifications/stream"
curl -s -o /dev/null -w 'bff %{http_code}\n'            "$API/api/v1/bff/audit/event-types"
# CORS preflight answered by the service: expect 200 and an Access-Control-Allow-Origin header
curl -si -X OPTIONS "$API/api/v1/orders" \
  -H 'Origin: https://cloudnative2026.github.io' -H 'Access-Control-Request-Method: POST' \
  -H 'Access-Control-Request-Headers: authorization,content-type' | grep -iE '^HTTP|access-control-allow-origin'
```

All four should print **401** (reached the service, token missing).

Then in the browser at `https://cloudnative2026.github.io`:

1. Log in with Entra ID; the catalog loads (RDS + ms-catalog + gateway). As admin, create a product too.
2. Create an order: it appears in Orders (ms-orders → ms-catalog over the Docker network).
3. A toast appears within a few seconds (ms-orders → RabbitMQ → ms-notifications → SSE through the gateway).
4. Request the receipt, then read it in Mailpit through a tunnel: `ssh -i labsuser.pem -L 8025:localhost:8025 ec2-user@<APP_EIP>` and open `http://localhost:8025`.
5. As admin, the Audit and Reports pages show the order (ms-orders → Kafka → ms-audit / ms-report → ms-bff). On the kafka host, `docker exec kafka-1 /opt/kafka/bin/kafka-topics.sh --bootstrap-server kafka-1:29092 --list` now shows `orders.events`, `audit.timeline` and the `*.DLT` topics.

---

## 13. Every new lab session

1. *Start Lab*, wait for the green dot, open the console.
2. EC2: the three instances should be *Running* (start any that are stopped). RDS: `pedidos360-db` *Available* (start it if stopped).
3. Nothing to change on the hosts: private IPs, the RDS endpoint and the Elastic IP are the same, and the containers restart on boot. Run the 401 check from step 12.
4. If the app host came up before Kafka was reachable, the Kafka topics may not have been created: `docker compose -f compose.app.yml restart ms-orders ms-audit ms-report`.
5. Update the three AWS credential secrets in each GitHub repo that will deploy this session.
6. RabbitMQ/Kafka public IPs changed: use the new ones for SSH and the RabbitMQ UI.

---

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Gateway returns `{"message":"Not Found"}` | no route matches the path | check the routes in step 9; paths are case-sensitive |
| Gateway returns `503`/`504` `Service Unavailable` | integration cannot reach the app host | wrong `<APP_EIP>` in the integration, port missing from `sg-app`, or the container is down |
| Gateway returns 404 from Spring (JSON with `"status":404`) | path reached the service but was rewritten | the integration is missing the `overwrite:path = $request.path` mapping |
| Browser: *CORS policy* error | API Gateway CORS turned on, or a preflight not proxied | disable CORS on the API; check the `OPTIONS` curl in step 12 |
| Random `401` with a valid token | host cannot reach `login.microsoftonline.com`, or token audience/tenant mismatch | `curl -I https://login.microsoftonline.com` on the app host; check outbound rules |
| Service logs `Communications link failure` | RDS not available or `sg-rds` does not allow `sg-app` | check RDS status and the inbound rule |
| ms-orders/ms-audit logs `Connection to node -1 ... could not be established` or `localhost:9092` | Kafka advertises the wrong address, or 9094/9096 missing from `sg-kafka` | `.env` on the kafka host must hold its **private** IP and `sg-kafka` must allow all three ports; `docker compose -f compose.kafka.yml up -d` again |
| Containers restart with exit code 137 | out of memory | use t3.large; check `docker stats` |
| `no basic auth credentials` on pull | ECR login expired (tokens last 12 h) or no instance profile | rerun `aws ecr get-login-password ...`; attach `LabInstanceProfile` (EC2 → Actions → Security → Modify IAM role) |
| RDS creation fails on monitoring role | Enhanced Monitoring enabled | recreate with it unticked |
