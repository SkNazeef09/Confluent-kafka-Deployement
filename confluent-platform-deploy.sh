##########################################
# Confluent Platform 8.3 - Deployment Runbook
# Nodes: kafka1, kafka2, kafka3, cc (Control Center)
# Run each section on the node indicated in its header.
##########################################


##########################################
# SECTION 1 - ALL NODES (kafka1-3 + cc), before creating the AMI
##########################################

#### Update and install necessary packages ####
sudo apt-get update && sudo apt-get -y install curl wget gnupg2 ca-certificates lsb-release unzip net-tools jq netcat-traditional

#### Install Java 21 ####
sudo apt install openjdk-21-jdk -y
java -version

#### Kernel settings ####
sudo sysctl vm.swappiness=1
echo 'vm.swappiness=1' | sudo tee --append /etc/sysctl.conf
sudo sysctl -w vm.max_map_count=262144
echo 'vm.max_map_count=262144' | sudo tee --append /etc/sysctl.conf

#### Configure Confluent Platform 8.3 repo ####
sudo mkdir -p /etc/apt/keyrings
wget -qO - https://packages.confluent.io/deb/8.3/archive.key | gpg --dearmor | sudo tee /etc/apt/keyrings/confluent.gpg > /dev/null

CP_DIST=$(lsb_release -cs)
echo "Types: deb
URIs: https://packages.confluent.io/deb/8.3
Suites: stable
Components: main
Architectures: $(dpkg --print-architecture)
Signed-by: /etc/apt/keyrings/confluent.gpg

Types: deb
URIs: https://packages.confluent.io/clients/deb/
Suites: ${CP_DIST}
Components: main
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/confluent.gpg" | sudo tee /etc/apt/sources.list.d/confluent-platform.sources > /dev/null
sudo apt-get update

#### Install Confluent Platform (Enterprise) ####
sudo apt-get install -y confluent-platform
confluent version
## If "command not found", install the CLI:
# (curl -sL --http1.1 https://cnfl.io/cli | sudo sh -s -- -b /usr/local/bin latest)
# confluent version

#### Create data directories ####
sudo mkdir -p /var/lib/kafka/data
sudo mkdir -p /var/lib/kafka/metadata
sudo mkdir -p /var/lib/schema-registry
sudo mkdir -p /var/lib/kafka-connect
sudo mkdir -p /usr/share/confluent-hub-components
sudo chown -R cp-kafka:confluent /var/lib/kafka /var/lib/schema-registry /var/lib/kafka-connect
getent passwd | egrep 'cp-kafka|cp-schema-registry|cp-kafka-connect'

#### Generate Cluster ID (run on ONE node only - SAVE the output) ####
/usr/bin/kafka-storage random-uuid

##########################################
# >>> Create an AMI at this point and launch 2 more instances from it <<<
##########################################


##########################################
# SECTION 2 - From your LOCAL machine: send key to kafka1
##########################################
scp -i abc.pem abc.pem ubuntu@<kafka1-public-ip>:~/.ssh/


##########################################
# SECTION 3 - kafka1: SSH agent profile
##########################################
chmod 400 ~/.ssh/abc.pem
cat >> ~/.profile <<'EOF'
eval `ssh-agent`
ssh-add /home/ubuntu/.ssh/abc.pem
EOF
source ~/.profile


##########################################
# SECTION 4 - ALL 3 kafka nodes AND cc: /etc/hosts
##########################################
sudo tee -a /etc/hosts > /dev/null <<'EOF'
<private-ip-1> <private-dns-1> kafka1
<private-ip-2> <private-dns-2> kafka2
<private-ip-3> <private-dns-3> kafka3
<private-ip-4> <private-dns-4> cc
EOF


##########################################
# SECTION 5 - kafka1: install dsh (do NOT add cc)
##########################################
sudo apt-get install dsh -y
sudo tee /etc/dsh/machines.list > /dev/null <<'EOF'
kafka1
kafka2
kafka3
EOF
sudo sed -i 's/^remoteshell *=.*/remoteshell = ssh/' /etc/dsh/dsh.conf
dsh -a uptime


##########################################
# SECTION 6 - cc node: Control Center
##########################################

#### Configure Control Center repo ####
wget -qO - https://packages.confluent.io/confluent-control-center-next-gen/deb/archive.key | gpg --dearmor | sudo tee /etc/apt/keyrings/confluent-c3.gpg > /dev/null

echo "Types: deb
URIs: https://packages.confluent.io/confluent-control-center-next-gen/deb/
Suites: stable
Components: main
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/confluent-c3.gpg" | sudo tee /etc/apt/sources.list.d/confluent-control-center.sources > /dev/null
sudo apt-get update

#### Install Control Center ####
sudo apt install -y confluent-control-center-next-gen

#### Open-files limit check ####
systemctl show confluent-control-center -p LimitNOFILE
## If the value is below 16384:
sudo mkdir -p /etc/systemd/system/confluent-control-center.service.d
sudo tee /etc/systemd/system/confluent-control-center.service.d/override.conf > /dev/null <<'EOF'
[Service]
LimitNOFILE=100000
EOF
sudo systemctl daemon-reload

#### Configure Control Center ####
sudo cp /etc/confluent-control-center/control-center-production.properties /etc/confluent-control-center/control-center-production.properties.bak
sudo nano /etc/confluent-control-center/control-center-production.properties
## >>> Scroll to the END of the file and paste your whole config block <<<

#### Give Control Center ownership of its alert files ####
sudo chown -c cp-control-center /etc/confluent-control-center/trigger_rules-generated.yml
sudo chown -c cp-control-center /etc/confluent-control-center/alertmanager-generated.yml

#### Start Prometheus and Alertmanager ####
sudo systemctl enable prometheus
sudo systemctl start prometheus
sudo systemctl enable alertmanager
sudo systemctl start alertmanager
sudo systemctl status prometheus --no-pager
sudo systemctl status alertmanager --no-pager
curl http://localhost:9090/-/healthy
curl http://localhost:9093/-/healthy

#### From kafka1: confirm brokers can reach Prometheus ####
dsh -a curl -s http://cc:9090/-/healthy


##########################################
# SECTION 7 - kafka1: Kafka brokers
##########################################

#### Configure Kafka properties ####
dsh -a sudo mv /etc/kafka/server.properties /etc/kafka/server.properties.bak
sudo nano /etc/kafka/server.properties
## >>> Paste your server.properties on EVERY node (node.id / listeners differ per node) <<<

#### Format and initialise Kafka storage ####
CLUSTER_ID=YOUR_GENERATED_UUID_HERE
dsh -a sudo /usr/bin/kafka-storage format -t $CLUSTER_ID -c /etc/kafka/server.properties
dsh -a sudo chown -R cp-kafka:confluent /var/lib/kafka

#### (Optional) Broker heap size - run on each node ####
dsh -a "sudo mkdir -p /etc/systemd/system/confluent-server.service.d && printf '[Service]\nEnvironment=\"KAFKA_HEAP_OPTS=-Xms2g -Xmx2g\"\n' | sudo tee /etc/systemd/system/confluent-server.service.d/override.conf && sudo systemctl daemon-reload"

#### Start Kafka cluster ####
dsh -a sudo systemctl enable confluent-server
dsh -a sudo systemctl start confluent-server
dsh -a sudo systemctl status confluent-server --no-pager
sudo journalctl -u confluent-server -f      # Ctrl+C to exit

#### Working with Kafka ####
kafka-metadata-quorum --bootstrap-server kafka1:9092 describe --status
kafka-broker-api-versions --bootstrap-server kafka1:9092
kafka-topics --bootstrap-server kafka1:9092 --create --topic test-topic --partitions 3 --replication-factor 3
kafka-console-producer --bootstrap-server kafka1:9092 --topic test-topic
kafka-console-consumer --bootstrap-server kafka2:9092 --topic test-topic --from-beginning
kafka-topics --bootstrap-server kafka1:9092 --describe --topic test-topic


##########################################
# SECTION 8 - kafka1: Schema Registry
##########################################
dsh -a sudo mv /etc/schema-registry/schema-registry.properties /etc/schema-registry/schema-registry.properties.bak
sudo nano /etc/schema-registry/schema-registry.properties
## >>> Paste your schema-registry.properties on ALL nodes <<<

dsh -a sudo systemctl enable confluent-schema-registry
dsh -a sudo systemctl restart confluent-schema-registry
dsh -a sudo systemctl status confluent-schema-registry --no-pager
curl http://kafka1:8081/subjects
curl http://kafka2:8081/subjects
curl http://kafka3:8081/subjects


##########################################
# SECTION 9 - kafka1: Kafka Connect
##########################################
dsh -a sudo mv /etc/kafka/connect-distributed.properties /etc/kafka/connect-distributed.properties.bak
sudo nano /etc/kafka/connect-distributed.properties
## >>> Paste your connect-distributed.properties on ALL nodes <<<

dsh -a sudo systemctl enable confluent-kafka-connect
dsh -a sudo systemctl restart confluent-kafka-connect
dsh -a sudo systemctl status confluent-kafka-connect --no-pager
curl http://kafka1:8083/connectors


##########################################
# SECTION 10 - cc node: start Control Center
##########################################
sudo systemctl enable confluent-control-center
sudo systemctl start confluent-control-center
sudo systemctl status confluent-control-center --no-pager
sudo journalctl -u confluent-control-center -n 100 --no-pager
## (Wait 2-3 minutes)
curl -I http://localhost:9021
## Browser: http://<cc-public-ip>:9021


##########################################
# SECTION 11 - kafka1: Using Kafka Connect (Datagen -> S3)
##########################################

#### Install connector plugins on all workers ####
dsh -a sudo confluent connect plugin install confluentinc/kafka-connect-datagen:latest --plugin-directory /usr/share/confluent-hub-components --force
dsh -a sudo confluent connect plugin install confluentinc/kafka-connect-s3:latest --plugin-directory /usr/share/confluent-hub-components --force

#### Rolling restart of Connect, one worker at a time ####
ssh kafka1 sudo systemctl restart confluent-kafka-connect
ssh kafka2 sudo systemctl restart confluent-kafka-connect
ssh kafka3 sudo systemctl restart confluent-kafka-connect
dsh -a sudo systemctl status confluent-kafka-connect --no-pager
## (Wait 2-5 minutes)
curl -s http://kafka1:8083/connector-plugins | jq '.[].class' | grep Datagen
curl -s http://kafka1:8083/connector-plugins | jq '.[].class' | grep S3Sink
curl -s http://kafka1:8083/connector-plugins | jq .

#### Check logs ####
sudo journalctl -u confluent-kafka-connect -f      # Ctrl+C to exit

#### >>> Attach an IAM role (with S3 access) to all three kafka nodes <<<

#### Datagen connector ####
kafka-topics --bootstrap-server kafka1:9092 --create --topic datagen-orders --partitions 3 --replication-factor 3

cat > datagen-connector.json <<'EOF'
{
  "name": "datagen-orders-connector",
  "config": {
    "connector.class": "io.confluent.kafka.connect.datagen.DatagenConnector",
    "kafka.topic": "datagen-orders",
    "quickstart": "orders",
    "key.converter": "org.apache.kafka.connect.storage.StringConverter",
    "value.converter": "org.apache.kafka.connect.json.JsonConverter",
    "value.converter.schemas.enable": "false",
    "max.interval": "100",
    "iterations": "1000000",
    "tasks.max": "3"
  }
}
EOF

curl -X POST -H "Content-Type: application/json" -d @datagen-connector.json http://kafka1:8083/connectors
curl -s http://kafka1:8083/connectors/datagen-orders-connector/status | jq .

#### S3 sink connector (replace YOUR_BUCKET first) ####
cat > s3-sink-connector.json <<'EOF'
{
  "name": "s3-sink-orders",
  "config": {
    "connector.class": "io.confluent.connect.s3.S3SinkConnector",
    "tasks.max": "3",
    "topics": "datagen-orders",
    "s3.region": "us-east-1",
    "s3.bucket.name": "YOUR_BUCKET",
    "flush.size": "3000",
    "storage.class": "io.confluent.connect.s3.storage.S3Storage",
    "format.class": "io.confluent.connect.s3.format.json.JsonFormat",
    "key.converter": "org.apache.kafka.connect.storage.StringConverter",
    "value.converter": "org.apache.kafka.connect.json.JsonConverter",
    "value.converter.schemas.enable": "false",
    "schema.compatibility": "NONE",
    "partitioner.class": "io.confluent.connect.storage.partitioner.DefaultPartitioner"
  }
}
EOF

curl -X POST -H "Content-Type: application/json" -d @s3-sink-connector.json http://kafka1:8083/connectors
curl -s http://kafka1:8083/connectors/s3-sink-orders/status | jq .
curl -s http://kafka1:8083/connectors/datagen-orders-connector | jq .


##########################################
# SECTION 12 - Stopping the cluster
##########################################

#### On cc ####
sudo systemctl stop confluent-control-center prometheus alertmanager

#### On kafka1 ####
dsh -a sudo systemctl stop confluent-kafka-connect
dsh -a sudo systemctl stop confluent-schema-registry
dsh -a sudo systemctl stop confluent-server
