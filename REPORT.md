# CSS4005 Final Project Report


## 0. Cover

| | |
|---|---|
| Student | Myrzakhmet Bakdaulet, ID 23068143 |
| Course / stream | CSS4005-ENG-1 |
| Track | AWS Learner Lab |
| Region / zones | us-east-1, zones us-east-1a and us-east-1b |
| Repository | https://github.com/bakhyttuly/ci-bakdaulet-myrzakhm-8873-cloud-platform (public) |
| Demo video (if torn down) | TODO link |
| Submission date | 2026-12-18 |

## 1. Variant applied

| Field | My value | Where it is applied (file / screenshot) |
|---|---|---|
| theme | Volunteer shifts | `APP_NAME=volunteer-shifts` in `deploy/kubernetes/app-config.yaml`; item type "shift" (screenshot `docs/img/01-alb-app.png`) |
| resource_prefix | `ci-bakdaulet-myrzakhm-8873` | `terraform/variables.tf`, resource names and tags (`docs/img/02-ec2-list.png`) |
| vpc_cidr | 10.139.0.0/16 | `terraform/main.tf` (aws_vpc), subnet plan in section 3 |
| traffic_pattern | scheduled-peaks | HPA min 2 / max 6 (`deploy/kubernetes/app-hpa.yaml`), load test in section 5 |
| rpo | 1 hour | hourly `pg_dump` to S3 by cron (`scripts/pg-backup.sh`), section 7 |
| rto | 1 hour | restore test: 0.08 s for the test dataset (section 7) |
| monthly_budget_usd | 40 | cost section 13 |
| db_engine | PostgreSQL 14, self-hosted on a VM | `terraform/postgres-setup.sh`, instance `ci-bakdaulet-myrzakhm-8873-postgres` |
| clickhouse_required | yes | ClickHouse VM `ci-bakdaulet-myrzakhm-8873-clickhouse` (`terraform/clickhouse-setup.sh`); app wiring: see section 7 |
| cluster | k3s, fixed 3 nodes | 1 server + 2 workers (`terraform/k3s-server.sh`, `k3s-worker.sh`) |
| hpa_cpu_target | 70 % | `deploy/kubernetes/app-hpa.yaml` |
| password_min_length | 14 | PostgreSQL `credcheck.password_min_length=14`, `PASSWORD_MIN_LENGTH=14` in the app ConfigMap |
| password_require_symbol | yes | `credcheck.password_min_special=1`, app checker |
| alert_cpu_pct | 70 | `terraform/alarms.tf` (5 CPU alarms) |
| alert_5xx_per_min | 10 | `terraform/alarms.tf` (`alb-5xx-high`) |
| backup_retention_days | 7 | S3 lifecycle rule on `backups/` (expiration 7 days) |


**Evidence**

![Application served through the ALB (version 1.0.0)](docs/img/01-alb-app.png)

![The five original EC2 instances, all running (the sixth, the Postgres replica, was added later, see section 7)](docs/img/02-ec2-list.png)

## 2. Architecture

### 2.1 Diagram

![Architecture](docs/img/architecture.png)

Traffic path: internet -> Application Load Balancer (HTTP :80 and HTTPS :443 with a self-signed certificate) -> NodePort 30080 on the two worker nodes -> Service -> application pods (two replicas, spread across zones) -> PostgreSQL VM in a DB subnet. Supporting services: ECR (image registry), S3 bucket (backups and attachments), NAT gateway (outbound traffic from private tiers), CloudWatch alarms + SNS topic, GitHub Actions (CI).

### 2.2 Shared responsibility

AWS runs the physical hardware, the hypervisor, the ALB, S3, ECR and CloudWatch. I am responsible for everything above the hypervisor: OS patching of six EC2 instances, k3s, PostgreSQL and ClickHouse installation, configuration, backups, restore and failover, security groups, IAM usage, and the application. Because the database is self-hosted on a VM, the work that RDS would do (automated backups, patching, minor-version upgrades, failover, monitoring) is mine; in this project I implemented hourly logical backups and a tested restore, and I did **not** implement automatic failover (see sections 7 and 14).

### 2.3 Architecture Decision Records

**ADR-1: PostgreSQL self-hosted on a dedicated VM.**
Context: the variant requires a self-hosted engine; managed DB gives R7 = 0 and a managed DB inside Kubernetes is capped. Decision: one EC2 instance in a DB subnet, no public IP, 5432 reachable only from the k3s security group. Alternatives: RDS (forbidden by the variant), PostgreSQL as a StatefulSet in k3s (capped by the rubric, and ties data to node disks). Consequences: full control over roles, extensions and the password policy (`credcheck`); I carry the operational burden; a single node means no automatic failover.

**ADR-2: k3s with a fixed three-node cluster instead of EKS.**
Context: variant `k3s-fixed-3-nodes`; Learner Lab budget and restrictions. Decision: one server and two workers (1 + 2 across two zones) on t3.small instances. Alternatives: EKS (control-plane cost, Learner Lab limits), kubeadm (more setup time). Consequences: cheap and quick to build; the control plane is a single node (not HA); the node zone labels were applied by hand with `kubectl label` and should be moved into `--node-label` in the install scripts.

**ADR-3: ALB -> NodePort 30080 instead of an Ingress controller.**
Context: need an external entry point with health checks at `/readyz`. Decision: ALB target group on workers' port 30080, Kubernetes Service type NodePort. Alternatives: Traefik/NGINX ingress in the cluster (extra component, more time). Consequences: simple, fewer moving parts; no host/path routing; HTTPS terminates nowhere yet (only an HTTP listener exists).

**ADR-4: Hourly logical backups to S3 instead of snapshots only.**
Context: RPO = 1 h, retention = 7 days. Decision: `pg_dump -Fc` hourly by cron, uploaded to `s3://<prefix>-bucket/backups/`, expiry 7 days via lifecycle rule. Alternatives: EBS snapshots with Data Lifecycle Manager (not done, see section 6), WAL archiving (better RPO, more work). Consequences: worst-case data loss is about one hour, exactly the RPO; restore time grows with database size.

**ADR-5: S3 bucket created by CLI, managed in Terraform through a data source.**
Context: the Learner Lab SCP denies `s3:GetBucketObjectLockConfiguration`, which the AWS provider calls when it reads a bucket it manages (documented Learner Lab limitation, `docs/img/27-s3-scp-error.png`). Decision: create the bucket with `aws s3api create-bucket`, reference it with `data "aws_s3_bucket"`, and manage versioning, public access block, encryption and lifecycle as separate resources. Alternatives: skip Terraform for S3 (loses IaC). Consequences: bucket creation itself is not reproducible by `terraform apply` alone.

**ADR-6 (accepted risk): k3s nodes run in public subnets.**
Context: time and cost (a NAT gateway for private nodes is billed hourly). Decision: nodes have public IPs, but their security group only accepts 30080 from the ALB security group and node-to-node traffic from itself; there is no SSH, access is by SSM Session Manager. Consequences: a larger attack surface than private subnets; planned fix is to move nodes into the private app subnets.

## 3. Networking

**Subnet plan** (defaults from `terraform/variables.tf`):

| Tier | Zone | CIDR | Route |
|---|---|---|---|
| public-1 | us-east-1a | 10.139.1.0/24 | 0.0.0.0/0 -> Internet Gateway |
| public-2 | us-east-1b | 10.139.2.0/24 | 0.0.0.0/0 -> Internet Gateway |
| private app-1 | us-east-1a | 10.139.11.0/24 | 0.0.0.0/0 -> NAT gateway |
| private app-2 | us-east-1b | 10.139.12.0/24 | 0.0.0.0/0 -> NAT gateway |
| db-1 | us-east-1a | 10.139.21.0/24 | private route table (NAT for outbound only) |
| db-2 | us-east-1b | 10.139.22.0/24 | private route table |

**Security groups**

| Group | Rule | Source | Port | Why |
|---|---|---|---|---|
| lb | inbound | internet | 80, 443 | public entry point (only 80 has a listener) |
| k3s | inbound | lb SG | 30080 | ALB -> NodePort only |
| k3s | inbound | itself | all | k3s node-to-node traffic |
| postgres | inbound | k3s SG | 5432 | only the cluster may reach the DB |
| clickhouse | inbound | k3s SG | 8123 | only the cluster may reach ClickHouse |

**Second layer (NACL):** a network ACL `<prefix>-db-nacl` (`terraform/nacl.tf`) is attached to the three DB subnets. Inbound: TCP 5432 (PostgreSQL) and 8123 (ClickHouse) only from the VPC CIDR `10.139.0.0/16`, plus ephemeral ports 1024-65535 (TCP/UDP) for return traffic. Outbound: ephemeral TCP to the VPC, TCP 443 and 80, UDP 53 (DNS) and UDP 123 (NTP); everything else is denied by the default rule 32767. After applying it, `/readyz` through the ALB still returned `db: true` and a manual backup still uploaded to S3, so the allowed paths are sufficient (`docs/img/35-nacl.png`). NACLs are stateless, so the ephemeral ranges are required; the SGs remain the finer-grained control.

![DB subnet NACL rules](docs/img/35-nacl.png)

**Evidence:** `docs/img/03-postgres-sg.png` shows the Postgres group with port 5432 allowed only from the k3s security group (`FromCidr: []`), so the database is not reachable from the internet or from the public tier except via the cluster group.

**DB reachability tests.** (1) Both database VMs have no public IP (`PublicIp: None`) and a TCP connect to `10.139.21.15:5432` from my laptop over the internet fails (`docs/img/46-db-no-public-ip.png`). (2) From the ClickHouse VM, which sits in the same DB subnet tier but is not in the k3s security group, a connect to the database on 5432 is blocked by the security group (`docs/img/47-db-blocked-clickhouse.png`). (3) From the k3s server the same connect succeeds (`docs/img/48-db-open-k3s.png`). The tests use the replica `10.139.22.168`, because the original primary was stopped after the failover drill. So the database is reachable only from the app tier by security-group reference.

![DB VMs without public IP, port unreachable from the internet](docs/img/46-db-no-public-ip.png)

![5432 blocked from the ClickHouse VM](docs/img/47-db-blocked-clickhouse.png)

![5432 open from the k3s node](docs/img/48-db-open-k3s.png)


**Evidence**

![Postgres security group: port 5432 only from the k3s security group](docs/img/03-postgres-sg.png)

## 4. Compute, Linux and the Kubernetes cluster

- **Provisioning:** `terraform/k3s-server.sh`, `k3s-worker.sh`, `postgres-setup.sh`, `clickhouse-setup.sh` run as EC2 user data; Ubuntu 22.04 AMI; all six instances carry `LabInstanceProfile`; the replica (added last) uses a short user-data script that only installs PostgreSQL 14 and is then configured by hand.
- **Hardening / access:** no security group allows port 22, and access is through AWS Systems Manager Session Manager only. `ss -tulpn` on the k3s server (`docs/img/04-ss-tulpn.png`) shows `sshd` still listening on 0.0.0.0:22 inside the OS (unreachable from outside because no security-group rule allows it; it should also be disabled in the user-data script), the k3s API on 6443 (reachable only inside the VPC security group), kubelet/metrics ports bound to 127.0.0.1, and the flannel VXLAN port 8472/udp for node-to-node traffic. Services run as non-root where applicable.
- **Cluster:** three nodes (`docs/img/05-kubectl-nodes.png`): server `ip-10-139-1-125` (1a), workers `ip-10-139-1-134` (1a) and `ip-10-139-2-224` (1b). Zone labels `topology.kubernetes.io/zone` were set with `kubectl label` (`docs/img/05a-zone-labels.png`). After the drain test both pods had landed in us-east-1a (spread constraints apply only at scheduling time), so I ran `kubectl rollout restart`; the new pods run one on `ip-10-139-2-224` (us-east-1b) and one on `ip-10-139-1-134` (us-east-1a) (`docs/img/05b-pods-zones.png`).
- **Workload** (`deploy/kubernetes/`): Deployment `volunteer-app`, 2 replicas, image from ECR pinned by tag (git SHA), `runAsNonRoot` (uid 10001), `allowPrivilegeEscalation: false`, requests 100m/128Mi and limits 500m/512Mi, readiness `/readyz`, liveness `/healthz`, `topologySpreadConstraints` on the zone label (maxSkew 1, DoNotSchedule), ConfigMap `volunteer-app-config`, Service NodePort 30080. Secrets `volunteer-app-secrets` and `ecr-cred` were created with `kubectl create secret` from values generated outside git; they are not in the repository.
- **HPA:** CPU target 70 %, min 2, max 6 (`docs/img/06-hpa.png`).
- **Rolling update and rollback:** `kubectl rollout restart` and `kubectl rollout undo` on the Deployment; `kubectl rollout history` shows revisions 1 and 2 (`docs/img/07-rollout.png`). Note: this was a restart, not a new image tag, so the `undo` message about `last-applied-configuration` is expected and harmless.
- **Node drill:** `kubectl drain ip-10-139-1-134` evicted a pod, which was rescheduled onto `ip-10-139-1-125`; both pods returned to `1/1` and the site stayed available through the second replica (`docs/img/08-drain.png`, `docs/img/08b-drain-pods.png`). This was a node drain, not a full zone failure.
- **Zone-worker loss drill (node VM stopped):** I stopped the worker VM in us-east-1b (`aws ec2 stop-instances`, 01:09:39 UTC, `docs/img/49-zone-stop-node.png`). A loop of 30 requests through the ALB returned **29 x HTTP 200 and one HTTP 504** (the load balancer briefly still sent a request to the stopped node), and `kubectl get nodes` showed `ip-10-139-2-224` as `NotReady` in zone 1b (`docs/img/50-zone-site-answers.png`). Kubernetes marks the pods of a dead node for eviction only after the default 5 minute toleration, so the second replica on the 1a node kept serving meanwhile.
- **Node replacement by Terraform:** the next `terraform apply` (run to add the HTTPS listener) reported `6 added, 2 changed, 2 destroyed` and also replaced the stopped worker with a new instance (launch time 01:18 UTC, `docs/img/51-node-replaced-ec2.png`); I did not review why Terraform chose to replace it before confirming the apply. The new node `ip-10-139-2-128` joined k3s by itself within about a minute, but had no zone label, so the third pod stayed `Pending` (the topology spread rule needs the label) until I ran `kubectl label node ... topology.kubernetes.io/zone=us-east-1b` and deleted the stale node object. Afterwards three nodes were `Ready` (two in 1a, one in 1b) and two pods `Running` on different zones (`docs/img/52-new-node-https.png`, `docs/img/53-cluster-recovered.png`). This matches the course text for `k3s-fixed-3-nodes`: node replacement is done by re-applying Terraform. Gap: the zone label is still manual and should be set in the k3s join script with `--node-label`.

![Stopping the 1b worker VM](docs/img/49-zone-stop-node.png)

![30 requests: 29 x 200 and one 504; node NotReady](docs/img/50-zone-site-answers.png)

![New worker launched by Terraform](docs/img/51-node-replaced-ec2.png)

![New node joined, HTTPS readyz OK](docs/img/52-new-node-https.png)

![Cluster recovered: 3 nodes, pods on two zones](docs/img/53-cluster-recovered.png)


**Evidence**

![Listening ports on the k3s server (ss -tulpn)](docs/img/04-ss-tulpn.png)

![Nodes, pods and HPA](docs/img/05-kubectl-nodes.png)

![Node zone labels](docs/img/05a-zone-labels.png)

![Pods spread across us-east-1a and us-east-1b after restart](docs/img/05b-pods-zones.png)

![HPA with 70 % CPU target, 2-6 replicas](docs/img/06-hpa.png)

![Rollout history and rollback](docs/img/07-rollout.png)

![Node drain: pod evicted](docs/img/08-drain.png)

![Pod rescheduled, both replicas ready](docs/img/08b-drain-pods.png)

## 5. Load balancing and auto scaling

- **Load balancer:** ALB `ci-bakdaulet-myrzakhm-8873-alb`, listener HTTP :80 -> target group `volunteer-app-tg` (port 30080, health check `/readyz`), targets: the two worker nodes. The application answers through the ALB (`docs/img/01-alb-app.png`, `docs/img/09-readyz.png`: `{"ready":true,"checks":{"db":true,"storage":true}}`).
- **Scaling policy and traffic pattern:** HPA on CPU 70 %, between 2 and 6 replicas, matches `scheduled-peaks`: a low baseline of 2 pods and a quick scale-out for predictable bursts. A time-based scale-up before the peak (CronJob or scheduled scaling) was **not** implemented. Node-level scaling does not exist because the cluster has a fixed three nodes.
- **Load test:** a busybox `load` Deployment with three replicas generated requests; HPA showed `cpu 166%/70%` and scaled to the maximum of 6 replicas, spread over all three nodes (`docs/img/10-hpa-load.png`, `docs/img/10b-load-pods.png`). The scale-in back to 2 replicas and latency/request graphs were not captured.
- **Self-healing:** after `drain` pods are rescheduled (section 4). Pod kill: I deleted one of the two pods with `kubectl delete pod`; while it was being replaced, six requests through the ALB all returned HTTP 200 and a new pod (12 s old) appeared and went through its readiness probe (`docs/img/44-pod-kill.png`). A node VM was stopped (not terminated) and replaced by Terraform, see section 4.

![Pod deleted, site keeps answering 200, new pod created](docs/img/44-pod-kill.png)
- **HTTPS:** `terraform/https.tf` generates a self-signed certificate (`tls_self_signed_cert`, RSA 2048, valid one year, CN = ALB DNS name), imports it into ACM and adds an HTTPS listener on port 443 (policy `ELBSecurityPolicy-TLS13-1-2-2021-06`) forwarding to the same target group. `curl -k https://<alb>/readyz` returns `{"ready":true,"checks":{"db":true,"storage":true}}` (`docs/img/52-new-node-https.png`). Because the certificate is self-signed, browsers show a warning; with a real domain I would use a free ACM-issued certificate instead. The private key of the demo certificate is in the Terraform state (kept local and gitignored), and port 80 is not yet redirected to HTTPS.


**Evidence**

![/readyz through the ALB: db and storage true](docs/img/09-readyz.png)

![HPA under load: cpu 166%/70%, 6 replicas](docs/img/10-hpa-load.png)

![Pods spread across all three nodes during the load test](docs/img/10b-load-pods.png)

## 6. Storage

- **Bucket `ci-bakdaulet-myrzakhm-8873-bucket`:** versioning Enabled, Block Public Access all four settings true, SSE-S3 (AES256) default encryption, lifecycle rules: (1) non-current versions expire after 7 days and objects move to STANDARD_IA after 30 days; (2) prefix `backups/` expires after 7 days (`docs/img/11-s3-settings.png`).
- **Presigned URLs:** the application code implements presigned attachment URLs, but the running cluster uses `STORAGE_BACKEND=local`. I therefore demonstrated the mechanism directly with the AWS CLI: an object `attachments/att.txt` was uploaded and `aws s3 presign --expires-in 20` produced a link that returned HTTP 200 immediately and **HTTP 403 after 25 seconds**, while Block Public Access stays on (`docs/img/45-presigned.png`). The deployed app itself does not use S3 yet.

![Presigned URL: 200 before expiry, 403 after](docs/img/45-presigned.png)
- **DB data disk / snapshots:** **not done.** PostgreSQL data lives on the instance root volume; there is no separate encrypted data disk and no snapshot schedule. Logical backups to S3 (section 7) are the only backup mechanism.


**Evidence**

![S3 bucket: Block Public Access, versioning, lifecycle rules](docs/img/11-s3-settings.png)

## 7. Self-hosted database

- **Engine:** PostgreSQL 14 on Ubuntu 22.04, one VM `ci-bakdaulet-myrzakhm-8873-postgres` (10.139.21.15, us-east-1a, t3.small, no public IP). A second VM `ci-bakdaulet-myrzakhm-8873-postgres-replica` (10.139.22.168, us-east-1b) runs as a **hot-standby streaming replica** (asynchronous). See "Replication and failover drill" below.
- **ClickHouse:** a ClickHouse VM (10.139.22.22, us-east-1b) is provisioned by Terraform and reachable only from the k3s security group; `clickhouse-server` is `active` and `SELECT version()` returns 26.11.23.9 (`docs/img/31-clickhouse.png`). The application reads `CLICKHOUSE_URL` as an optional environment variable (the Kubernetes Secret key `clickhouse-url` is optional); the connection from the pods and real analytics queries were **not completed**.
- **Roles:** `admin` (owner of objects), `app_rw` (SELECT/INSERT/UPDATE/DELETE on tables and sequences), `app_ro` (SELECT only); default privileges set for new tables. Denied actions shown (`docs/img/12-roles-denied.png`): `app_ro` DELETE -> permission denied for table items; `app_ro` CREATE TABLE -> permission denied for schema public; `app_rw` DROP TABLE -> must be owner of table items. After the ownership change the application still works (`/readyz` returns `db: true`).
- **Password policy:** extension `credcheck` with `password_min_length = 14` and `password_min_special = 1`. A short password was rejected ("password length should match the configured credcheck.password_min_length (14)"), a 15-character password without a symbol was rejected ("password does not contain the configured credcheck.password_min_special characters (1)"), a strong password with a symbol was accepted (`docs/img/13-credcheck.png`, `docs/img/13b-credcheck-nosym.png`). The application enforces the same rule in `/api/admin/check-password` and has unit tests in `tests/test_app.py` run by CI: `test_password_checker`, `test_weak_passwords_rejected`, `test_strong_password_accepted`, `test_app_default_min_length_is_14`. The `credcheck` settings were applied manually with `ALTER SYSTEM`; they are not yet in `postgres-setup.sh` (known gap).
- **Backups:** `/usr/local/bin/pg-backup.sh` runs `pg_dump -Fc campus` and uploads to `s3://ci-bakdaulet-myrzakhm-8873-bucket/backups/campus-<UTC timestamp>.dump`; cron `0 * * * *` (hourly) matches RPO = 1 h; S3 lifecycle deletes dumps after 7 days (= `backup_retention_days`). There is no snapshot-based backup.
- **Restore test:** three rows were inserted as `app_rw`, a fresh backup was taken, downloaded from S3 and restored into a new database `campus_restore`; `SELECT` returned all three rows and `time pg_restore` reported 0.08 s elapsed (`docs/img/14-restore.png`). This is far below RTO = 1 h; for a larger database the time scales with its size.
- **Replication setup:** Terraform creates the replica VM (`terraform/replica.tf`) and a self-referencing security-group rule for 5432 between DB nodes. The rest was configured by hand over Session Manager: role `replicator` (REPLICATION LOGIN, password generated on the VM and never stored in git), a `pg_hba.conf` line `host replication replicator 10.139.22.0/24 scram-sha-256` on the primary, then `pg_basebackup -R -X stream` on the replica (45 MB, `docs/img/38-replica-basebackup.png`). The replica does not have the `credcheck` module, so its `shared_preload_libraries` entry had to be removed from `postgresql.auto.conf` (known gap: password policy is not enforced on the standby). Evidence: `pg_stat_replication` on the primary shows `10.139.22.168`, `state = streaming`, `sync_state = async`; a row inserted on the primary appeared on the replica, where `pg_is_in_recovery()` is `t` (`docs/img/36-replication-primary.png`, `docs/img/37-replica-standby.png`).
- **Failover drill (manual, timed, UTC):** 00:16:03 the primary was stopped (`systemctl stop postgresql`, `docs/img/43-primary-stop-time.png`) right after inserting a marker row; 00:16:45 `SELECT pg_promote()` on the replica returned `t` (`docs/img/39-promote.png`); 00:17:09 the application `DB_URL` host was switched to the replica with `kubectl set env`; 00:29:10 `/readyz` returned `db: true` again (`docs/img/40-app-recovered.png`, `docs/img/42-pods-readyz.png`). **Measured RTO ~ 13 min 7 s; RPO = 0** in this test, the marker row existed on the new primary (`docs/img/41-no-data-loss.png`).
  **Why the RTO was long:** the promoted replica initially listened only on localhost and had no `pg_hba.conf` rule for the VPC, so the first application pods crashed (`server closed the connection unexpectedly`) and Kubernetes backed off; after I added `listen_addresses='*'` and the rule and restarted the pods the application recovered. The pure promote step took 42 s, and with the replica prepared in advance I would expect a total of about 1-2 minutes. The failover is **manual**, the replica is asynchronous (a real crash could lose the last seconds of writes), there is no automatic promotion, no re-pointing via a stable DNS name, and the old primary was not rebuilt as a standby. Both RTO and RPO measured here are within the variant targets (RTO 1 h, RPO 1 h) only because the drill was run by hand.
- **Restore path without a standby:** launch a new instance from Terraform, restore the latest dump (RPO <= 1 h).

![Replication on the primary](docs/img/36-replication-primary.png)

![Replica in standby mode with the replicated row](docs/img/37-replica-standby.png)

![pg_promote on the replica](docs/img/39-promote.png)

![Application healthy again on the replica](docs/img/40-app-recovered.png)

![Pods and readyz after the switch](docs/img/42-pods-readyz.png)

![Marker row present on the new primary](docs/img/41-no-data-loss.png)

**Self-hosted vs managed (RDS):**

| Aspect | Self-hosted on EC2 (this project) | RDS PostgreSQL |
|---|---|---|
| Backups | my cron + S3 lifecycle, tested restore | automated snapshots + point-in-time recovery |
| Patching | manual `apt` | managed maintenance windows |
| Failover | async streaming replica, manual promote (tested) | Multi-AZ, automatic |
| Monitoring | CloudWatch CPU only | enhanced metrics, Performance Insights |
| Cost | cheap instance, but my time | higher price per hour |
| Effort / risk | high, mistakes are mine | low |

Conclusion: self-hosting teaches the full operational picture and meets the variant, but for a production service with an RTO of one hour I would use Multi-AZ RDS (or at least the streaming replica built here plus an automated promotion tool and a stable endpoint).


**Evidence**

![Role separation: denied actions for app_ro and app_rw](docs/img/12-roles-denied.png)

![Weak password rejected by credcheck](docs/img/13-credcheck.png)

![Password without symbol rejected; password with symbol accepted](docs/img/13b-credcheck-nosym.png)

![Backup, restore into campus_restore, 3 rows, 0.08 s](docs/img/14-restore.png)

![ClickHouse service active, version 26.11.23.9](docs/img/31-clickhouse.png)

## 8. Identity and secrets

- **IAM:** all instances use the Learner Lab `LabInstanceProfile` / `LabRole`, which is broader than needed. Least-privilege policy I would attach instead (S3 only for the backup/attachment bucket, SSM Parameter Store only under the project path, ECR pull):

```json
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": ["s3:PutObject","s3:GetObject","s3:ListBucket"],
      "Resource": ["arn:aws:s3:::ci-bakdaulet-myrzakhm-8873-bucket",
                   "arn:aws:s3:::ci-bakdaulet-myrzakhm-8873-bucket/*"] },
    { "Effect": "Allow", "Action": ["ssm:GetParameter","ssm:GetParameters"],
      "Resource": "arn:aws:ssm:us-east-1:749953620222:parameter/ci-bakdaulet-myrzakhm-8873/*" },
    { "Effect": "Allow", "Action": ["ecr:GetAuthorizationToken"], "Resource": "*" },
    { "Effect": "Allow", "Action": ["ecr:BatchGetImage","ecr:GetDownloadUrlForLayer"],
      "Resource": "arn:aws:ecr:us-east-1:749953620222:repository/ci-bakdaulet-myrzakhm-8873-app" }
  ]
}
```

- **Secrets today (honest status):** the database passwords and the k3s token are generated by Terraform `random_password` and are injected into EC2 user data via `templatefile`. Therefore they are visible in the instance user data and stored in the local Terraform state (which is git-ignored). Application secrets (`DB_PASSWORD`, `SECRET_KEY`) live in Kubernetes Secrets created by `kubectl` and are not in git. **A secret manager (SSM Parameter Store SecureString) was not implemented**; migrating it would recreate the running VMs, so it was left as the main known gap with this plan: store each secret as a SecureString under `/ci-bakdaulet-myrzakhm-8873/...`, let instances fetch them at boot through the instance profile, and remove `templatefile` injection.
- **No secret in git / images:** `git ls-files | grep -E 'tfstate|\.env|\.tfvars'` returns nothing; `.gitignore` excludes state, `.env`, `*.tfvars`, `*.pem`, `*.key`; gitleaks runs in CI over the full history and reports "No leaks detected" (`docs/img/15-gitleaks.png`); the Trivy image scan finds no real secret (one false positive, see section 10). Terraform outputs contain no secrets.
- **Rotation plan:** rotate DB role passwords with `ALTER ROLE ... PASSWORD` (the credcheck policy applies), update the Kubernetes Secret and run `kubectl rollout restart deployment/volunteer-app`; rotate `SECRET_KEY` the same way (sessions are invalidated); rotate the ECR pull secret (valid 12 h) on each deploy. Rotation was not performed.


**Evidence**

![gitleaks: no leaks detected](docs/img/15-gitleaks.png)

![ECR repository created by Terraform](docs/img/28-ecr-apply.png)

## 9. Containers and CI/CD

- **Image:** `Dockerfile` builds the application as a non-root user; repository `749953620222.dkr.ecr.us-east-1.amazonaws.com/ci-bakdaulet-myrzakhm-8873-app` with `IMMUTABLE` tags and scan-on-push; tags are the short git SHA (pushed tag `445848f`).
- **Pipeline** (`.github/workflows/ci.yml`): `test` (ruff lint and format check, pytest), `secrets-scan` (gitleaks, full history), `image-scan` (docker build with the commit SHA tag, then Trivy for HIGH/CRITICAL that have a fix, build fails on findings), `iac-checks` (`terraform fmt -check`, `init -backend=false`, `validate`, and a report-only Trivy config scan).
- **Runs:** run #8 is fully green (`docs/img/16-ci-green.png`). Run #7 is a run where a check blocked the build: Trivy found two "AsymmetricPrivateKey" matches inside a library's bytecode (`docs/img/17-ci-blocked.png`); I confirmed it was a test key inside the third-party `google-auth` package, not my secret, and excluded that single file explicitly. (Run #6 failed only because the pinned `trivy-action` version could not be resolved; I switched to the Trivy Docker image.)
- **Deploy and rollback:** deployment is manual with `kubectl apply -f deploy/kubernetes/` and an image tag equal to the git SHA; rollback with `kubectl rollout undo` (section 4). Automated deploy from CI was **not** implemented.
- **How CI authenticates to the cloud:** it does not. Learner Lab credentials are temporary and must not be stored as GitHub Secrets, so CI only builds and scans; pushing to ECR is done locally with a short-lived token. In a normal account I would use GitHub OIDC with an IAM role limited to ECR push.


**Evidence**

![CI run #8: all four jobs green](docs/img/16-ci-green.png)

![CI run #7: Trivy blocked the build (false-positive key in library bytecode)](docs/img/17-ci-blocked.png)

## 10. Security checks : findings table

| Check | Tool | Finding | Severity | Status |
|---|---|---|---|---|
| Secret scan | gitleaks | No leaks in the full history | - | passed |
| Image scan | Trivy | 0 HIGH/CRITICAL OS vulnerabilities (Debian 13.8); 2 "private key" matches in `google/auth/crypt/__pycache__/_python_rsa...pyc` | HIGH | false positive (library test key), accepted, file excluded in CI |
| IaC scan | Trivy config (report only) | `terraform/main.tf`: 20 failures (14 HIGH, 6 CRITICAL), e.g. IMDSv2 not required (AVD-AWS-0028); `terraform/alarms.tf`: SNS topic not encrypted (AVD-AWS-0095); Kubernetes: ConfigMap flagged as storing secrets (AVD-KSV-0109) and `readOnlyRootFilesystem` not set (AVD-KSV-0014). All 20 `main.tf` findings, including the six CRITICAL ones, are listed in the run #8 log; I did not triage them one by one and they remain open | HIGH / CRITICAL | accepted for this submission (gate is report-only). KSV-0109 is a false positive: the key `PASSWORD_MIN_LENGTH` holds the number 14, not a secret. Planned fixes: `metadata_options { http_tokens = "required" }` on all instances, KMS-encrypted SNS topic, read-only root filesystem with an `emptyDir` for writable paths |
| Password policy | DB + app + CI test | weak and symbol-less passwords rejected (min 14, symbol required) | - | passed |
| Network review | manual | DB only from k3s SG; k3s nodes in public subnets with public IPs; NACL on the DB subnets added | medium | nodes: accepted risk (ADR-6) |
| Storage review | manual | bucket private, versioned, encrypted, lifecycle set; local storage used for attachments in the cluster | low | accepted |
| IAM review | manual | all instances use broad `LabRole` | medium | accepted (Learner Lab limitation), least-privilege policy documented in section 8 |
| TLS | manual | HTTPS listener with a self-signed certificate on the ALB; HTTP :80 is still served and not redirected | medium | accepted: self-signed because there is no domain; redirect and ACM certificate planned |
| Secrets in user data | manual | DB passwords and k3s token appear in EC2 user data and Terraform state | high | **not fixed**, migration plan in section 8 |


![Trivy IaC scan: Terraform findings](docs/img/29-trivy-iac-terraform.png)

![Trivy IaC scan: Kubernetes findings](docs/img/30-trivy-iac-k8s.png)

## 11. Infrastructure as Code

- **Structure:** a single root module in `terraform/`: `providers.tf`, `main.tf` (network, security groups, ALB, instances, random passwords), `ecr.tf`, `s3.tf`, `alarms.tf`, `outputs.tf`, `variables.tf`, and four user-data scripts. No child modules.
- **State:** local state, git-ignored (`*.tfstate*`); it is not protected by a remote backend or locking (accepted for a single-user lab).
- **State check:** `terraform state list` shows every managed resource (`docs/img/25-state-list.png`) and `terraform plan` reports "No changes. Your infrastructure matches the configuration." (`docs/img/26-plan-nochanges.png`).
- **CI:** `terraform fmt -check` and `terraform validate` run in the `iac-checks` job.
- **Reproducibility:** TODO fill in after the teardown: time of `terraform destroy`, and (if repeated) the time of the next `terraform apply`. Note: the S3 bucket must be created with the CLI first (ADR-5).


**Evidence**

![terraform state list: all managed resources](docs/img/25-state-list.png)

![terraform plan: no changes](docs/img/26-plan-nochanges.png)

## 12. Monitoring and logging

- **Alerts (6 CloudWatch alarms, SNS topic `<prefix>-alerts`):** CPU > 70 % on each of the five original instances (the replica has no alarm yet) (period 5 min, one datapoint, matching basic EC2 monitoring) and ALB `HTTPCode_Target_5XX_Count` > 10 per minute. `docs/img/18-alarms-list.png` shows the six alarms.
- **Firing and resolving:** I loaded two cores on the Postgres VM with `yes > /dev/null`; the alarm `<prefix>-cpu-high-postgres` went from OK to **In alarm** (CPU about 100 %, 22:15 UTC) and back to **OK** after the load stopped (`docs/img/19-alarm-firing.png`, `docs/img/20-alarm-ok.png`). The SNS topic has no subscriber, so no notification was delivered.
- **Dashboard:** CloudWatch dashboard `<prefix>-overview` (`terraform/monitoring.tf`) with ALB requests and 5xx, target response time and healthy hosts, k3s node CPU and database CPU, with the 70 % alarm line (`docs/img/32-dashboard.png`). The request spike at the right is the load test and the failover outage is visible as a drop in healthy hosts.
- **Logs and `request_id`:** the application writes structured JSON to stdout and returns an `X-Request-ID` header; `curl -i` showed `x-request-id: 4907d92f17404bb7` and the same id was found in the pod log line with status 200 (`docs/img/34-request-id-log.png`). Centralized log shipping (CloudWatch Logs or similar) was **not** set up; logs are read with `kubectl logs`.


**Evidence**

![Six CloudWatch alarms](docs/img/18-alarms-list.png)

![Alarm cpu-high-postgres in ALARM during the load](docs/img/19-alarm-firing.png)

![Alarm back to OK after the load stopped](docs/img/20-alarm-ok.png)

![CloudWatch dashboard, last 3 hours](docs/img/32-dashboard.png)

![Request id found in the pod log](docs/img/34-request-id-log.png)

## 13. High availability, Well-Architected and cost

- **Zone-failure drills:** a node drain, the stop of the whole 1b worker VM (29 of 30 requests answered, one 504 as user-visible impact, section 4) and a database failover (section 7) were performed. Not done: stopping every resource of a zone at once. Pods are spread over two zones and the database has a standby in the second zone, so the loss of one zone is survivable for the data layer after a manual promotion; the k3s server (control plane, us-east-1a) remains a single point of failure.
- **Well-Architected (one paragraph per pillar):**
  - *Operational excellence:* everything is in Terraform and Kubernetes manifests, CI runs on every push, alarms and a dashboard exist; runbooks are limited to this report.
  - *Security:* private DB tier with security-group-only access, role separation and password policy, scans in CI, no secrets in git; weaknesses: self-signed TLS only (no HTTP to HTTPS redirect), secrets in user data, public nodes, broad IAM role.
  - *Reliability:* HPA, zone spreading, health checks, hourly tested backups; the database has an asynchronous streaming replica in the second zone with a tested manual failover; weaknesses: no automatic promotion, single k3s server, ALB without HTTPS.
  - *Performance efficiency:* HPA scales pods on CPU; nodes are fixed, so capacity above six pods is limited by node size.
  - *Cost optimization:* small instances and lifecycle rules; the 24/7 design is more expensive than the budget (see below).
  - *Sustainability:* teardown after the demo and right-sized instances avoid idle resources; ARM instances and scheduled shutdown would reduce it further.
- **Cost:** estimate for a 24/7 month in us-east-1 from public on-demand prices (not exported from the AWS Pricing Calculator): six t3.small instances ~$91 (6 x $0.0208/h x 730 h), NAT gateway ~ $33 plus data processing, Application Load Balancer ~ $22, public IPv4 addresses (NAT EIP and three k3s nodes) ~ $15, EBS root volumes ~ $4; total **~ $165 per month, well above the $40 budget**. Actual spend in Learner Lab: the counter shows **$0 of $50** (`docs/img/22-lab-spend.png`); it updates with a delay and the environment ran only for hours. A monthly AWS Budget of $40 with an 80 % actual-spend notification to the SNS topic exists (`terraform/budget.tf`, `docs/img/33-budget.png`: $0.00 used, healthy).

![AWS Budget, $40 monthly](docs/img/33-budget.png)
  Optimizations to reach the budget: (1) remove the NAT gateway (~ -$33 and one public IP) by using VPC endpoints or by keeping nodes public with strict security groups; (2) stop workers and databases outside the scheduled peaks (the `scheduled-peaks` pattern), about 50-70 % less compute; (3) use t4g/ARM or t3.micro for ClickHouse and workers, and Spot for workers; (4) drop public IPv4 addresses from k3s nodes by moving them to private subnets behind the existing ALB; (5) S3 lifecycle to IA and expiry (already applied).
- **Teardown proof:** TODO after recording the demo run `terraform destroy` and attach `docs/img/23-destroy.png` plus an empty EC2/ALB/NAT list `docs/img/24-empty.png`. Note that the S3 bucket and the ECR repository were created/managed outside plain Terraform destroy (bucket by CLI; ECR has `force_delete = true`), so delete the bucket manually if it is not removed.


**Evidence**

![Learner Lab spend counter](docs/img/22-lab-spend.png)

![Learner Lab SCP blocks bucket creation through Terraform (ADR-5)](docs/img/27-s3-scp-error.png)

## 14. Reflection

- **Hardest problem:** the Learner Lab restrictions. The AWS provider could not create the S3 bucket because the SCP blocks `GetBucketObjectLockConfiguration`; I solved it by creating the bucket with the CLI and using a data source (ADR-5). A close second was the SSM agent on the instances: it started before the instance profile was attached and needed a reboot to register.
- **What I would do differently / next:** put the secrets in SSM Parameter Store from the start (so user data holds no passwords), automate the failover (promotion tool and a stable DB endpoint) and prepare the replica fully in code, move the k3s nodes into private subnets, redirect HTTP to HTTPS with a real ACM certificate, create the DB data disk and snapshot schedule, ship logs centrally, and deploy automatically from CI with OIDC.
- **Tools and AI use:** Terraform, k3s/kubectl, PostgreSQL with credcheck, AWS CLI and console, GitHub Actions, gitleaks, Trivy, Docker. I used AI assistants (ChatGPT and Claude) as a step-by-step guide for commands and for reviewing outputs; I ran every command myself and checked the results. 
