#!/usr/bin/env bash

# The brokers must advertise this instance's private IP so the app host can reach them.
TOKEN=$(curl -sX PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')
KAFKA_HOST=$(curl -s -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/local-ipv4)

# "kafka" is the old single-node container; removed so its port 9092 is free.
docker stop kafka-ui kafka kafka-1 kafka-2 kafka-3 || true
docker rm kafka-ui kafka kafka-1 kafka-2 kafka-3 || true

# Shared network so brokers, the controller quorum and kafka-ui reach each other by container name.
docker network create kafka-net || true

# Three KRaft nodes (broker + controller each) so topics can use RF 3 with min.insync.replicas=2.
# Clients use ${KAFKA_HOST}:9092/9094/9096; brokers talk to each other on INTERNAL (kafka-N:29092).
for i in 1 2 3; do
  port=$((9090 + 2 * i))
  docker run -d \
    --name kafka-$i \
    --network kafka-net \
    --restart unless-stopped \
    -p $port:9092 \
    -e CLUSTER_ID=KGu2PO-0Tq2bj7fSSDVSZg \
    -e KAFKA_NODE_ID=$i \
    -e KAFKA_PROCESS_ROLES=broker,controller \
    -e KAFKA_LISTENERS=PLAINTEXT://:9092,INTERNAL://:29092,CONTROLLER://:9093 \
    -e KAFKA_ADVERTISED_LISTENERS=PLAINTEXT://${KAFKA_HOST}:$port,INTERNAL://kafka-$i:29092 \
    -e KAFKA_LISTENER_SECURITY_PROTOCOL_MAP=PLAINTEXT:PLAINTEXT,INTERNAL:PLAINTEXT,CONTROLLER:PLAINTEXT \
    -e KAFKA_INTER_BROKER_LISTENER_NAME=INTERNAL \
    -e KAFKA_CONTROLLER_LISTENER_NAMES=CONTROLLER \
    -e KAFKA_CONTROLLER_QUORUM_VOTERS=1@kafka-1:9093,2@kafka-2:9093,3@kafka-3:9093 \
    -e KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR=3 \
    -e KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR=3 \
    -e KAFKA_TRANSACTION_STATE_LOG_MIN_ISR=2 \
    -e KAFKA_DEFAULT_REPLICATION_FACTOR=3 \
    -e KAFKA_MIN_INSYNC_REPLICAS=2 \
    -e KAFKA_GROUP_INITIAL_REBALANCE_DELAY_MS=0 \
    -e KAFKA_LOG_DIRS=/var/lib/kafka/data \
    -e KAFKA_AUTO_CREATE_TOPICS_ENABLE=false \
    -e "KAFKA_HEAP_OPTS=-Xms384m -Xmx384m" \
    -v kafka_${i}_data:/var/lib/kafka/data \
    apache/kafka:4.2.1
done

docker run -d \
  --name kafka-ui \
  --network kafka-net \
  --restart unless-stopped \
  -p 8080:8080 \
  -e KAFKA_CLUSTERS_0_NAME=local \
  -e KAFKA_CLUSTERS_0_BOOTSTRAPSERVERS=kafka-1:29092,kafka-2:29092,kafka-3:29092 \
  -e DYNAMIC_CONFIG_ENABLED=true \
  ghcr.io/kafbat/kafka-ui:latest
