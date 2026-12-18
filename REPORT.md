# CSS4005 Final Project Report

> Items marked **⚠** must be checked or filled in by the student before export. Screenshots go into `docs/img/` under the file names used below (resource prefix `ci-bakdaulet-myrzakhm-8873` must be visible in each).

## 0. Cover

| | |
|---|---|
| Student | Myrzakhmet Bakdaulet, ID 23068143 |
| Course / stream | CSS4005-ENG-⚠ |
| Track | AWS Learner Lab |
| Region / zones | us-east-1, zones us-east-1a and us-east-1b |
| Repository | https://github.com/bakhyttuly/ci-bakdaulet-myrzakhm-8873-cloud-platform (public) |
| Demo video (if torn down) | ⚠ link |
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

## 2. Architecture

### 2.1 Diagram

![Architecture](docs/img/architecture.png)

Traffic path: internet → Application Load Balancer (HTTP :80) → NodePort 30080 on the two worker nodes → Service → application pods (two replicas, spread across zones) → PostgreSQL VM in a DB subnet. Supporting services: ECR (image registry), S3 bucket (backups and attachments), NAT gateway (outbound traffic from private tiers), CloudWatch alarms + SNS topic, GitHub Actions (CI).

### 2.2 Shared responsibility

AWS runs the physical hardware, the hypervisor, the ALB, S3, ECR and CloudWatch. I am responsible for everything above the hypervisor: OS patching of five EC2 instances, k3s, PostgreSQL and ClickHouse installation, configuration, backups, restore and failover, security groups, IAM usage, and the application. Because the database is self-hosted on a VM, the work that RDS would do (automated backups, patching, minor-version upgrades, failover, monitoring) is mine; in this project I implemented hourly logical backups and a tested restore, and I did **not** implement automatic failover (see sections 7 and 14).

### 2.3 Architecture Decision Records

**ADR-1: PostgreSQL self-hosted on a dedicated VM.**
Context: the variant requires a self-hosted engine; managed DB gives R7 = 0 and a managed DB inside Kubernetes is capped. Decision: one EC2 instance in a DB subnet, no public IP, 5432 reachable only from the k3s security group. Alternatives: RDS (forbidden by the variant), PostgreSQL as a StatefulSet in k3s (capped by the rubric, and ties data to node disks). Consequences: full control over roles, extensions and the password policy (`credcheck`); I carry the operational burden; a single node means no automatic failover.

**ADR-2: k3s with a fixed three-node cluster instead of EKS.**
Context: variant `k3s-fixed-3-nodes`; Learner Lab budget and restrictions. Decision: one server and two workers (1 + 2 across two zones) on t3.small instances. Alternatives: EKS (control-plane cost, Learner Lab limits), kubeadm (more setup time). Consequences: cheap and quick to build; the control plane is a single node (not HA); the node zone labels were applied by hand with `kubectl label` and should be moved into `--node-label` in the install scripts.

**ADR-3: ALB → NodePort 30080 instead of an Ingress controller.**
Context: need an external entry point with health checks at `/readyz`. Decision: ALB target group on workers' port 30080, Kubernetes Service type NodePort. Alternatives: Traefik/NGINX ingress in the cluster (extra component, more time). Consequences: simple, fewer moving parts; no host/path routing; HTTPS terminates nowhere yet (only an HTTP listener exists).

**ADR-4: Hourly logical backups to S3 instead of snapshots only.**
Context: RPO = 1 h, retention = 7 days. Decision: `pg_dump -Fc` hourly by cron, uploaded to `s3://…-bucket/backups/`, expiry 7 days via lifecycle rule. Alternatives: EBS snapshots with Data Lifecycle Manager (not done, see section 6), WAL archiving (better RPO, more work). Consequences: worst-case data loss is about one hour, exactly the RPO; restore time grows with database size.

**ADR-5: S3 bucket created by CLI, managed in Terraform through a data source.**
Context: the Learner Lab SCP denies `s3:GetBucketObjectLockConfiguration`, which the AWS provider calls when it reads a bucket it manages (documented Learner Lab limitation, `docs/img/27-s3-scp-error.png`). Decision: create the bucket with `aws s3api create-bucket`, reference it with `data "aws_s3_bucket"`, and manage versioning, public access block, encryption and lifecycle as separate resources. Alternatives: skip Terraform for S3 (loses IaC). Consequences: bucket creation itself is not reproducible by `terraform apply` alone.

**ADR-6 (accepted risk): k3s nodes run in public subnets.**
Context: time and cost (a NAT gateway for private nodes is billed hourly). Decision: nodes have public IPs, but their security group only accepts 30080 from the ALB security group and node-to-node traffic from itself; there is no SSH, access is by SSM Session Manager. Consequences: a larger attack surface than private subnets; planned fix is to move nodes into the private app subnets.

## 3. Networking

**Subnet plan** (defaults from `terraform/variables.tf`):

| Tier | Zone | CIDR | Route |
|---|---|---|---|
| public-1 | us-east-1a | 10.139.1.0/24 | 0.0.0.0/0 → Internet Gateway |
| public-2 | us-east-1b | 10.139.2.0/24 | 0.0.0.0/0 → Internet Gateway |
| private app-1 | us-east-1a | 10.139.11.0/24 | 0.0.0.0/0 → NAT gateway |
| private app-2 | us-east-1b | 10.139.12.0/24 | 0.0.0.0/0 → NAT gateway |
| db-1 | us-east-1a | 10.139.21.0/24 | private route table (NAT for outbound only) |
| db-2 | us-east-1b | 10.139.22.0/24 | private route table |

**Security groups**

| Group | Rule | Source | Port | Why |
|---|---|---|---|---|
| lb | inbound | internet | 80, 443 | public entry point (only 80 has a listener) |
| k3s | inbound | lb SG | 30080 | ALB → NodePort only |
| k3s | inbound | itself | all | k3s node-to-node traffic |
| postgres | inbound | k3s SG | 5432 | only the cluster may reach the DB |
| clickhouse | inbound | k3s SG | 8123 | only the cluster may reach ClickHouse |

**Second layer (NACL):** not implemented. Only security groups are used. This is an accepted gap (see section 10).

**Evidence:** `docs/img/03-postgres-sg.png` shows the Postgres group with port 5432 allowed only from the k3s security group (`FromCidr: []`), so the database is not reachable from the internet or from the public tier except via the cluster group.

## 4. Compute, Linux and the Kubernetes cluster

- **Provisioning:** `terraform/k3s-server.sh`, `k3s-worker.sh`, `postgres-setup.sh`, `clickhouse-setup.sh` run as EC2 user data; Ubuntu 22.04 AMI; all five instances carry `LabInstanceProfile`.
- **Hardening / access:** no SSH key and no port 22 rule; access only through AWS Systems Manager Session Manager. Services run as non-root where applicable. ⚠ Add `ss -tulpn` output from one node (`docs/img/04-ss-tulpn.png`).
- **Cluster:** three nodes (`docs/img/05-kubectl-nodes.png`): server `ip-10-139-1-125` (1a), workers `ip-10-139-1-134` (1a) and `ip-10-139-2-224` (1b). Zone labels `topology.kubernetes.io/zone` were set with `kubectl label` (`docs/img/05a-zone-labels.png`). After the drain test both pods had landed in us-east-1a (spread constraints apply only at scheduling time), so I ran `kubectl rollout restart`; the new pods run one on `ip-10-139-2-224` (us-east-1b) and one on `ip-10-139-1-134` (us-east-1a) (`docs/img/05b-pods-zones.png`).
- **Workload** (`deploy/kubernetes/`): Deployment `volunteer-app`, 2 replicas, image from ECR pinned by tag (git SHA), `runAsNonRoot` (uid 10001), `allowPrivilegeEscalation: false`, requests 100m/128Mi and limits 500m/512Mi, readiness `/readyz`, liveness `/healthz`, `topologySpreadConstraints` on the zone label (maxSkew 1, DoNotSchedule), ConfigMap `volunteer-app-config`, Service NodePort 30080. Secrets `volunteer-app-secrets` and `ecr-cred` were created with `kubectl create secret` from values generated outside git; they are not in the repository.
- **HPA:** CPU target 70 %, min 2, max 6 (`docs/img/06-hpa.png`).
- **Rolling update and rollback:** `kubectl rollout restart` and `kubectl rollout undo` on the Deployment; `kubectl rollout history` shows revisions 1 and 2 (`docs/img/07-rollout.png`). Note: this was a restart, not a new image tag, so the `undo` message about `last-applied-configuration` is expected and harmless.
- **Node drill:** `kubectl drain ip-10-139-1-134` evicted a pod, which was rescheduled onto `ip-10-139-1-125`; both pods returned to `1/1` and the site stayed available through the second replica (`docs/img/08-drain.png`, `docs/img/08b-drain-pods.png`). This was a node drain, not a full zone failure.

## 5. Load balancing and auto scaling

- **Load balancer:** ALB `ci-bakdaulet-myrzakhm-8873-alb`, listener HTTP :80 → target group `volunteer-app-tg` (port 30080, health check `/readyz`), targets: the two worker nodes. The application answers through the ALB (`docs/img/01-alb-app.png`, `docs/img/09-readyz.png`: `{"ready":true,"checks":{"db":true,"storage":true}}`).
- **Scaling policy and traffic pattern:** HPA on CPU 70 %, between 2 and 6 replicas, matches `scheduled-peaks`: a low baseline of 2 pods and a quick scale-out for predictable bursts. A time-based scale-up before the peak (CronJob or scheduled scaling) was **not** implemented. Node-level scaling does not exist because the cluster has a fixed three nodes.
- **Load test:** a busybox `load` Deployment with three replicas generated requests; HPA showed `cpu 166%/70%` and scaled to the maximum of 6 replicas, spread over all three nodes (`docs/img/10-hpa-load.png`, `docs/img/10b-load-pods.png`). ⚠ Add the scale-in screenshot (replicas back to 2) if taken; graphs of latency/requests were not collected.
- **Self-healing:** pod rescheduling after `drain` is demonstrated (section 4). Killing a pod and terminating a node VM were **not** demonstrated.
- **HTTPS:** not implemented. Only an HTTP listener exists; planned: self-signed certificate imported into ACM/IAM and an HTTPS listener on 443.

## 6. Storage

- **Bucket `ci-bakdaulet-myrzakhm-8873-bucket`:** versioning Enabled, Block Public Access all four settings true, SSE-S3 (AES256) default encryption, lifecycle rules: (1) non-current versions expire after 7 days and objects move to STANDARD_IA after 30 days; (2) prefix `backups/` expires after 7 days (`docs/img/11-s3-settings.png`).
- **Presigned URLs:** the application code implements presigned attachment URLs, but the running cluster uses `STORAGE_BACKEND=local`, so S3 presigned URLs were **not** shown working or expiring in the deployed environment.
- **DB data disk / snapshots:** **not done.** PostgreSQL data lives on the instance root volume; there is no separate encrypted data disk and no snapshot schedule. Logical backups to S3 (section 7) are the only backup mechanism.

## 7. Self-hosted database

- **Engine:** PostgreSQL 14 on Ubuntu 22.04, one VM `ci-bakdaulet-myrzakhm-8873-postgres` (10.139.21.15, us-east-1a, t3.small, no public IP). **No replica, no replication, no failover drill** (not done; see section 14).
- **ClickHouse:** a ClickHouse VM (10.139.22.22, us-east-1b) is provisioned and reachable only from the k3s security group. The app reads `CLICKHOUSE_URL` as an optional environment variable; the integration with real analytics queries was **not completed** ⚠ (confirm the state of `clickhouse-server` before claiming more).
- **Roles:** `admin` (owner of objects), `app_rw` (SELECT/INSERT/UPDATE/DELETE on tables and sequences), `app_ro` (SELECT only); default privileges set for new tables. Denied actions shown (`docs/img/12-roles-denied.png`): `app_ro` DELETE → permission denied for table items; `app_ro` CREATE TABLE → permission denied for schema public; `app_rw` DROP TABLE → must be owner of table items. After the ownership change the application still works (`/readyz` returns `db: true`).
- **Password policy:** extension `credcheck` with `password_min_length = 14` and `password_min_special = 1`. A short password was rejected ("password length should match the configured credcheck.password_min_length (14)"), a 15-character password without a symbol was rejected ("password does not contain the configured credcheck.password_min_special characters (1)"), a strong password with a symbol was accepted (`docs/img/13-credcheck.png`, `docs/img/13b-credcheck-nosym.png`). The application enforces the same rule in `/api/admin/check-password` and has unit tests in `tests/` run by CI ⚠ (confirm the test names). The `credcheck` settings were applied manually with `ALTER SYSTEM`; they are not yet in `postgres-setup.sh` (known gap).
- **Backups:** `/usr/local/bin/pg-backup.sh` runs `pg_dump -Fc campus` and uploads to `s3://ci-bakdaulet-myrzakhm-8873-bucket/backups/campus-<UTC timestamp>.dump`; cron `0 * * * *` (hourly) matches RPO = 1 h; S3 lifecycle deletes dumps after 7 days (= `backup_retention_days`). There is no snapshot-based backup.
- **Restore test:** three rows were inserted as `app_rw`, a fresh backup was taken, downloaded from S3 and restored into a new database `campus_restore`; `SELECT` returned all three rows and `time pg_restore` reported 0.08 s elapsed (`docs/img/14-restore.png`). This is far below RTO = 1 h; for a larger database the time scales with its size.
- **Failover drill:** not done (there is no standby). With a single node the recovery path is: launch a new instance from Terraform, restore the latest dump (RPO ≤ 1 h of data loss).

**Self-hosted vs managed (RDS):**

| Aspect | Self-hosted on EC2 (this project) | RDS PostgreSQL |
|---|---|---|
| Backups | my cron + S3 lifecycle, tested restore | automated snapshots + point-in-time recovery |
| Patching | manual `apt` | managed maintenance windows |
| Failover | none (single node) | Multi-AZ, automatic |
| Monitoring | CloudWatch CPU only | enhanced metrics, Performance Insights |
| Cost | cheap instance, but my time | higher price per hour |
| Effort / risk | high, mistakes are mine | low |

Conclusion: self-hosting teaches the full operational picture and meets the variant, but for a production service with an RTO of one hour I would use Multi-AZ RDS (or at least a streaming replica with an automated promotion tool).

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

- **Secrets today (honest status):** the database passwords and the k3s token are generated by Terraform `random_password` and are injected into EC2 user data via `templatefile`. Therefore they are visible in the instance user data and stored in the local Terraform state (which is git-ignored). Application secrets (`DB_PASSWORD`, `SECRET_KEY`) live in Kubernetes Secrets created by `kubectl` and are not in git. **A secret manager (SSM Parameter Store SecureString) was not implemented**; migrating it would recreate the running VMs, so it was left as the main known gap with this plan: store each secret as a SecureString under `/ci-bakdaulet-myrzakhm-8873/…`, let instances fetch them at boot through the instance profile, and remove `templatefile` injection.
- **No secret in git / images:** `git ls-files | grep -E 'tfstate|\.env|\.tfvars'` returns nothing; `.gitignore` excludes state, `.env`, `*.tfvars`, `*.pem`, `*.key`; gitleaks runs in CI over the full history and reports "No leaks detected" (`docs/img/15-gitleaks.png`); the Trivy image scan finds no real secret (one false positive, see section 10). Terraform outputs contain no secrets.
- **Rotation plan:** rotate DB role passwords with `ALTER ROLE … PASSWORD` (the credcheck policy applies), update the Kubernetes Secret and run `kubectl rollout restart deployment/volunteer-app`; rotate `SECRET_KEY` the same way (sessions are invalidated); rotate the ECR pull secret (valid 12 h) on each deploy. Rotation was not performed.

## 9. Containers and CI/CD

- **Image:** `Dockerfile` builds the application as a non-root user; repository `749953620222.dkr.ecr.us-east-1.amazonaws.com/ci-bakdaulet-myrzakhm-8873-app` with `IMMUTABLE` tags and scan-on-push; tags are the short git SHA (pushed tag `445848f`).
- **Pipeline** (`.github/workflows/ci.yml`): `test` (ruff lint and format check, pytest), `secrets-scan` (gitleaks, full history), `image-scan` (docker build with the commit SHA tag, then Trivy for HIGH/CRITICAL that have a fix, build fails on findings), `iac-checks` (`terraform fmt -check`, `init -backend=false`, `validate`, and a report-only Trivy config scan).
- **Runs:** run #8 is fully green (`docs/img/16-ci-green.png`). Run #7 is a run where a check blocked the build: Trivy found two "AsymmetricPrivateKey" matches inside a library's bytecode (`docs/img/17-ci-blocked.png`); I confirmed it was a test key inside the third-party `google-auth` package, not my secret, and excluded that single file explicitly. (Run #6 failed only because the pinned `trivy-action` version could not be resolved; I switched to the Trivy Docker image.)
- **Deploy and rollback:** deployment is manual with `kubectl apply -f deploy/kubernetes/` and an image tag equal to the git SHA; rollback with `kubectl rollout undo` (section 4). Automated deploy from CI was **not** implemented.
- **How CI authenticates to the cloud:** it does not. Learner Lab credentials are temporary and must not be stored as GitHub Secrets, so CI only builds and scans; pushing to ECR is done locally with a short-lived token. In a normal account I would use GitHub OIDC with an IAM role limited to ECR push.

## 10. Security checks — findings table

| Check | Tool | Finding | Severity | Status |
|---|---|---|---|---|
| Secret scan | gitleaks | No leaks in the full history | – | passed |
| Image scan | Trivy | 0 HIGH/CRITICAL OS vulnerabilities (Debian 13.8); 2 "private key" matches in `google/auth/crypt/__pycache__/_python_rsa…pyc` | HIGH | false positive (library test key), accepted, file excluded in CI |
| IaC scan | Trivy config | ⚠ paste the result of the `iac-checks` log (report-only) | ⚠ | ⚠ |
| Password policy | DB + app + CI test | weak and symbol-less passwords rejected (min 14, symbol required) | – | passed |
| Network review | manual | DB only from k3s SG; k3s nodes in public subnets with public IPs; no NACL | medium | nodes: accepted risk (ADR-6); NACL not done |
| Storage review | manual | bucket private, versioned, encrypted, lifecycle set; local storage used for attachments in the cluster | low | accepted |
| IAM review | manual | all instances use broad `LabRole` | medium | accepted (Learner Lab limitation), least-privilege policy documented in section 8 |
| TLS | manual | HTTP only on the ALB, no HTTPS | high | **not fixed** |
| Secrets in user data | manual | DB passwords and k3s token appear in EC2 user data and Terraform state | high | **not fixed**, migration plan in section 8 |

## 11. Infrastructure as Code

- **Structure:** a single root module in `terraform/`: `providers.tf`, `main.tf` (network, security groups, ALB, instances, random passwords), `ecr.tf`, `s3.tf`, `alarms.tf`, `outputs.tf`, `variables.tf`, and four user-data scripts. No child modules.
- **State:** local state, git-ignored (`*.tfstate*`); it is not protected by a remote backend or locking (accepted for a single-user lab).
- **CI:** `terraform fmt -check` and `terraform validate` run in the `iac-checks` job.
- **Reproducibility:** ⚠ fill in after the teardown: time of `terraform destroy`, and (if repeated) the time of the next `terraform apply`. Note: the S3 bucket must be created with the CLI first (ADR-5).

## 12. Monitoring and logging

- **Alerts (6 CloudWatch alarms, SNS topic `…-alerts`):** CPU > 70 % on each of the five instances (period 5 min, one datapoint, matching basic EC2 monitoring) and ALB `HTTPCode_Target_5XX_Count` > 10 per minute. `docs/img/18-alarms-list.png` shows the six alarms.
- **Firing and resolving:** I loaded two cores on the Postgres VM with `yes > /dev/null`; the alarm `…-cpu-high-postgres` went from OK to **In alarm** (CPU about 100 %, 22:15 UTC) and back to **OK** after the load stopped (`docs/img/19-alarm-firing.png`, `docs/img/20-alarm-ok.png`). The SNS topic has no subscriber, so no notification was delivered.
- **Dashboards:** not built. **Centralized logging and the `request_id` query:** not done; the application logs structured JSON to stdout, readable with `kubectl logs`.

## 13. High availability, Well-Architected and cost

- **Zone-failure drill:** only a node drain was performed (section 4), not a real zone outage. Pods are spread over two zones, so one zone loss would leave at least one replica, but the database VM and the k3s server are single points of failure.
- **Well-Architected (one paragraph per pillar):**
  - *Operational excellence:* everything is in Terraform and Kubernetes manifests, CI runs on every push, alarms exist; there are no dashboards or runbooks beyond this report.
  - *Security:* private DB tier with security-group-only access, role separation and password policy, scans in CI, no secrets in git; weaknesses: no TLS, secrets in user data, public nodes, broad IAM role.
  - *Reliability:* HPA, zone spreading, health checks, hourly tested backups; weaknesses: single DB, single k3s server, no replica or failover.
  - *Performance efficiency:* HPA scales pods on CPU; nodes are fixed, so capacity above six pods is limited by node size.
  - *Cost optimization:* small instances and lifecycle rules; the 24/7 design is more expensive than the budget (see below).
  - *Sustainability:* teardown after the demo and right-sized instances avoid idle resources; ARM instances and scheduled shutdown would reduce it further.
- **Cost (⚠ confirm with the AWS Pricing Calculator and attach `docs/img/21-calculator.png`):** approximate 24/7 estimate for us-east-1: five t3.small instances ≈ $76, NAT gateway ≈ $33 + data, ALB ≈ $17, EBS and other ≈ $10, total ≈ $135 per month, **above the $40 budget**. Actual spend in Learner Lab: counter shows **$0 of $50** (`docs/img/22-lab-spend.png`); the counter updates with a delay, and the environment ran only for hours. A budget alert at $40 was not created ⚠ (AWS Budgets may be restricted in Learner Lab; mention the result).
  Optimizations to reach the budget: (1) remove the NAT gateway and use VPC endpoints or public nodes with strict security groups (−$33); (2) stop worker nodes and databases outside the scheduled peaks (scheduled-peaks pattern); (3) use t4g/ARM or t3.micro for ClickHouse and workers, and Spot for workers; (4) one ALB shared across services; (5) S3 lifecycle to IA/expiry (already applied).
- **Teardown proof:** ⚠ after recording the demo run `terraform destroy` and attach `docs/img/23-destroy.png` plus an empty EC2/ALB/NAT list `docs/img/24-empty.png`. Note that the S3 bucket and the ECR repository were created/managed outside plain Terraform destroy (bucket by CLI; ECR has `force_delete = true`), so delete the bucket manually if it is not removed.

## 14. Reflection

- **Hardest problem:** the Learner Lab restrictions. The AWS provider could not create the S3 bucket because the SCP blocks `GetBucketObjectLockConfiguration`; I solved it by creating the bucket with the CLI and using a data source (ADR-5). A close second was the SSM agent on the instances: it started before the instance profile was attached and needed a reboot to register.
- **What I would do differently / next:** put the secrets in SSM Parameter Store from the start (so user data holds no passwords), add a streaming replica in the second zone with a timed failover drill, move the k3s nodes into private subnets, add an HTTPS listener, create the DB data disk and snapshot schedule, add dashboards and centralized logs, and deploy automatically from CI with OIDC.
- **Tools and AI use:** Terraform, k3s/kubectl, PostgreSQL with credcheck, AWS CLI and console, GitHub Actions, gitleaks, Trivy, Docker. I used AI assistants (ChatGPT and Claude) as a step-by-step guide for commands and for reviewing outputs; I ran every command myself and checked the results. ⚠ Add anything else you used.
