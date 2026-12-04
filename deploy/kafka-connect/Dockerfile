# The Kafka Connect image for the cluster: Strimzi's own Kafka image (which the operator knows how to start and
# configure), plus Debezium's PostgreSQL connector, copied from Debezium's Connect image of the same version POC 4
# used in Compose. Built and pushed to the local registry by scripts/k8s-images.ps1 as
# localhost:5001/eai-kafka-connect:<tag>; the Helm chart (deploy/helm/eai/templates/kafka/connect.yaml) names that image.

# Stage 1 of the build: Debezium's image, used only as a source of files (nothing from it runs).
FROM quay.io/debezium/connect:3.7.1.Final AS debezium

# Stage 2: Strimzi's Kafka image. The tag pairs the Strimzi release with the Kafka version: it must match the
# operator's release and kafka.version in the Helm chart's values.yaml.
FROM quay.io/strimzi/kafka:1.3.1-kafka-4.3.1
# Strimzi's image loads every plugin folder under /opt/kafka/plugins. The connector folder holds Debezium's own
# jars and the PostgreSQL driver; Kafka's libraries come from the Strimzi image.
COPY --from=debezium /kafka/connect/debezium-connector-postgres /opt/kafka/plugins/debezium-connector-postgres
