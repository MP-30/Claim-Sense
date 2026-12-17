# ClaimSense system design

ClaimSense processes synthetic motor insurance claims for the fictional insurer NorthStar. For each submission, it checks coverage, calculates the amount supported by the survey and determines who may make the final decision. A small, covered claim can settle automatically. Every recommended rejection needs a person’s decision. 

## Follow one claim through the current system

```mermaid
flowchart LR
    Portal["Streamlit portal"] -->|Request upload URLs, confirm uploads, run samples or submit reviews| API["FastAPI"]
    Swagger["Swagger UI"] -->|Same endpoints| API
    Portal -->|PUT PDFs with presigned URLs on ECS| S3[("Private S3 bucket")]
    API -->|Verify uploaded objects| S3
    API -->|Save uploads in default Compose setup| Files[("Mounted data directory")]
    API -->|Send claim ID and return HTTP 202| Queue["SQS"]
    Queue -->|Invoke for each queued claim| Worker["Lambda"]
    Worker -->|Start or recover an upload| Graph["LangGraph"]
    API -->|Process a synchronous upload, run a sample or resume a review| Graph
    S3 -->|Claim PDFs for queued processing| Worker
    Files -->|Samples and local uploads| Graph
    Wording["Bundled fictional policy wording"] -->|Policy clauses for retrieval| Graph
    Graph -->|Extract facts, embed clauses, judge coverage and consistency, draft letter| Model["OpenAI"]
    DB[("PostgreSQL 18")] -->|Policy, garage and prior claims| Graph
    Graph -->|Save claim, audit events and thread checkpoints| DB
    DB -->|Queue, claim detail and audit history| API
```

### From submission to a recommendation

```mermaid
flowchart TD
    Upload["Upload claim form and survey report<br/>Police FIR is optional"] -->|Save PDFs and verify S3 objects| Queued["Create QUEUED claim and send ID to SQS"]
    Queued -->|Lambda takes over| Start["Set PROCESSING status<br/>Use the assigned thread ID"]
    Sample["Run a named sample"] -->|Reuse sample PDFs and replace its previous run| Start
    Start --> Intake["Intake · Extract typed facts from each PDF"]
    Intake --> Policy{"Policy found, vehicle matches, policy active,<br/>own damage covered and licence valid on loss date?"}
    Policy -->|Yes| Coverage["Retrieve up to six policy clauses<br/>Check for exclusions and record citations and confidence"]
    Coverage --> Amount["Calculate payable from survey items<br/>Apply depreciation, deductible and insured value limit"]
    Amount --> Fraud["Compare the documents and score fraud signals<br/>Include garage watchlist and prior claims"]
    Policy -->|No · record policy issues and skip payout assessment| Fraud
    Fraud --> Recommend{"Policy issue or coverage exclusion?"}
    Recommend -->|Yes| Reject["Recommend REJECT"]
    Recommend -->|No| Approve["Recommend APPROVE"]
    Reject --> Route["Choose who decides the claim"]
    Approve --> Route
```

### From recommendation to final decision

```mermaid
flowchart TD
    Risk{"Fraud score ≥ 50?"}
    Risk -->|Yes| SIU["PENDING_SIU<br/>Special Investigations Unit"]
    Risk -->|No| Review{"Any adjuster review condition?<br/>REJECT recommended, fraud score ≥ 25,<br/>total loss, payable > ₹50,000,<br/>or coverage confidence below high"}
    Review -->|Yes| Adjuster["PENDING_ADJUSTER<br/>Adjuster review queue"]
    Review -->|No| Auto["AUTO_APPROVE<br/>Use the calculated payable amount"]
    SIU --> Pause["Pause at human review<br/>Keep the thread checkpoint in PostgreSQL"]
    Adjuster --> Pause
    Pause --> Submit["Reviewer submits a decision in the portal<br/>Include notes when overriding the recommendation"]
    Submit --> Resume["API validates the review and resumes the saved thread"]
    Resume -->|Approve| Accept["Use the reviewer’s approved amount"]
    Resume -->|Reject| Decline["Set final amount to ₹0"]
    Auto --> Final["Generate the decision letter<br/>Save APPROVED or REJECTED, amount and final audit event"]
    Accept --> Final
    Decline --> Final
```

**Trace it in the portal.** For sample `CLM-1008`, the recorded run had a fraud score of 0 and an assessed payout of ₹90,000. Follow **No** at the fraud threshold, then **Yes** at the adjuster check because ₹90,000 exceeds ₹50,000. The portal shows `PENDING_ADJUSTER` until a reviewer submits a decision. The restart test approves this claim on its saved thread and checks the ₹90,000 letter. [Recorded run](evals/scorecards/2026-11-23.csv) · [Portal test](tests/test_portal_restart.py)

1. **Submit.** On LocalStack ECS, Streamlit requests presigned PUT URLs, sends the PDFs to S3, then calls `POST /claims/uploads/{claim_id}/complete`. The API verifies the uploads, stores their S3 location on a `QUEUED` claim, assigns a LangGraph thread and sends the claim ID to SQS. HTTP 202 includes a `Location` header for the claim. Docker Compose uses synchronous multipart uploads and the local uploads directory by default. [API routes](src/claim_sense/api/claims.py) · [Claim service](src/claim_sense/services/service.py)
2. **Read and assess.** Each PDF gets a separate model call and typed output. Python checks policy existence, vehicle registration, cover dates, own-damage cover and licence validity. A hard failure skips coverage retrieval and payout assessment and goes directly to the fraud check. Otherwise the graph retrieves policy clauses, asks the model about exclusions, then calculates the amount from the survey items. [Intake](src/claim_sense/services/intake.py) · [Graph edges](src/claim_sense/workflows/graph.py)
3. **Route.** The model compares the accounts in the form, survey and FIR. Python combines contradictions with prior claims and garage watchlist status, records their points and chooses the route. The portal reads the current status from the claim endpoint. Workflow failures appear as `FAILED` with an error. [Rules](src/claim_sense/domain/rules.py) · [Claim service](src/claim_sense/services/service.py)
4. **Review and finalize.** For a pending claim, the portal posts the review to `/claims/{claim_id}/review`. The service checks pending status, the approval amount against the available insured declared value (IDV), and notes for overrides. It resumes the saved thread. Python sets the final amount, using zero for rejection, and the model drafts the letter. The portal displays the saved letter and audit trail. Sending the letter to a customer would require a delivery integration. In authenticated environments, the API records the Cognito username as the reviewer. Local unauthenticated runs use the submitted name. [Portal](ui/portal.py) · [Review schema](src/claim_sense/schemas/schemas.py)

For example, uploading the PDFs from `CLM-1014` creates a new `CLM-U…` ID. The integration test supplies a police finding of intoxication, retrieves `EXC-4`, and checks that the recommendation is `REJECT` while the status is still `PENDING_ADJUSTER`. After the adjuster rejects, the same claim reads `REJECTED` with a ₹0 final amount. Use the ID from the upload response for both the review and the final GET. [Executable example](tests/test_claim_review.py)

## How the decision is calculated

**Coverage.** The retriever splits the policy wording on clause headings, embeds the clauses, and ranks them by cosine similarity to the claim facts. Up to six clauses go to the model. The service removes any cited exclusion ID outside that set and lowers confidence on unsupported citations or an exclusion with no valid citation. This checks clause membership. A reviewer still needs to judge whether the facts support the exclusion. [Retrieval](src/claim_sense/services/policy_rag.py) · [Coverage judgment](src/claim_sense/services/judgments.py)

**Payout.** Python starts with the surveyor’s assessed line items. Each line retains the part category, amount, depreciation rate, deduction and net amount. Zero-depreciation cover waives part depreciation. The ordinary payout subtracts depreciation and the compulsory deductible, with a floor of zero and a cap at IDV. Gross repairs above 75% of IDV use the total-loss calculation of IDV less deductible. For the clean fixture `CLM-1001`, ₹20,700 − ₹7,650 − ₹1,000 gives ₹12,050. [Payout rules](src/claim_sense/domain/rules.py) · [Reference payout test](tests/test_claim_review.py)

**Routing.** Apply these rows top to bottom. A recommendation describes coverage. A route selects the decision maker, so a claim with an approval recommendation can still require investigation. [Thresholds](src/claim_sense/core/config.py) · [Routing order](src/claim_sense/domain/rules.py)

| First matching condition | Route | Result |
| --- | --- | --- |
| Fraud score ≥ 50 | SIU_INVESTIGATION | Pause at PENDING_SIU |
| Recommended rejection, score ≥ 25, total loss, payable > ₹50,000, or coverage confidence below high | ADJUSTER_REVIEW | Pause at PENDING_ADJUSTER |
| Remaining eligible claims | AUTO_APPROVE | Generate letter and set APPROVED |

## What survives a restart

| Store | Contents and reader |
| --- | --- |
| Mounted `data/` | Docker Compose uses this directory for uploads, sample files, evaluation labels, and the policy cache. |
| Private S3 bucket | In the S3-backed configuration, the API signs upload URLs and the Lambda worker reads the claim PDFs. PostgreSQL stores the S3 location on the claim. |
| PostgreSQL application tables | `policies`, `garages` and `prior_claims` supply reference facts. `claims` holds the current status, thread ID, assessment, recommendation, final amount and letter. `audit_log` records the actor, time, step and result. Claim detail and queue endpoints read these tables. |
| PostgreSQL LangGraph tables | Checkpoints hold the execution state for a thread. A review uses its stored ID and `Command(resume=...)`. The Compose volume keeps both application records and checkpoints across API restarts. |

Startup creates tables. Loading reference rows is a separate operation. Rerunning a named sample clears its previous claim row and audit entries and allocates a new thread. For repeatable comparisons, use a dedicated demo database. Review status is published after the graph saves its interrupt checkpoint. Final decisions, letters and their final audit event commit together. [Persistence](src/claim_sense/db/repository.py) · [Application startup](src/claim_sense/main.py) · [Compose](docker-compose.yml)

## Verification and remaining course work

The portal shows survey deductions with their policy clauses, coverage wording, fraud signals, and a manager dashboard. Claim snapshots retain the retrieved wording as it appeared at decision time. The restart test submits a pending claim, replaces the API process, then approves the saved thread through Streamlit. The 20-claim scorecard records a missed vehicle-use exclusion on CLM-1015. The authenticated synthetic claim acceptance test remains open for AWS staging. [Portal tests](tests/test_portal_restart.py) · [Scorecard](evals/scorecards/2026-11-23.md)

The evaluator records initial routing and assessment before review. With `--resume`, it also times the simulated review and letter generation. Each final claim records total model cost and active processing time across both phases. The evaluator requires configured prices for the selected models, applies cached-input pricing to the reported cached tokens, and builds the shared policy index before starting the claim timer. [Evaluator](evals/run_evals.py) · [Cost calculation](src/claim_sense/integrations/llm.py)

## Lambda worker and recovery

The worker uses the same graph and PostgreSQL tables as the API. SQS receives a single claim ID per message. Streamlit refreshes the selected claim every three seconds while it is queued or processing.

| Boundary | Behavior |
| --- | --- |
| Accept upload | Save the claim and received audit record together in PostgreSQL, then send its ID to SQS before acknowledging submission. If dispatch fails, the portal can retry confirmation using the same uploaded PDFs and claim ID. |
| Execute or recover | Lambda holds a PostgreSQL advisory lock while running the claim. A redelivery resumes the saved LangGraph thread if processing is still active and skips claims that already finished or reached review. A crash during a graph step can repeat that step. |
| End processing | Save an automatic decision or save the interrupt before exposing a human review queue status. FastAPI handles the review request and resumes the checkpoint when a person decides. |
| Deliver repeatedly failing jobs | SQS redrives the message to a dead-letter queue after three unsuccessful deliveries. Its Lambda mapping marks an unfinished claim `FAILED` when the worker can connect to the database. |

A transactional outbox can recover automatically if the API stops after saving the claim but before sending its SQS message. The current flow recovers that window when the client retries confirmation. [Worker handler](src/claim_sense/lambda_worker.py) · [Terraform](https://github.com/MP-30/Claim-Sense-Terraform/blob/main/environments/localstack/worker.tf)


## AWS runtime and release boundary

The AWS Terraform root supports public or CIDR-restricted HTTPS access to Streamlit. One private Fargate task runs Streamlit and FastAPI, and Streamlit calls FastAPI over localhost. Cognito requires administrator-provisioned accounts to view or submit claims. The API verifies uploads in private S3 and submits the claim ID to SQS. A VPC-connected Lambda worker reads the files and shares private RDS PostgreSQL 18 with the API for claim records, audit history and checkpoints. The worker reaches the model service through the staging NAT Gateway. [Infrastructure overview](infra.md#3-aws-deployment) · [AWS Terraform](https://github.com/MP-30/Claim-Sense-Terraform#aws-deployment)

GitHub Actions builds the ECS and Lambda targets for `linux/amd64`. A manual release on `main` skips the build-only job and assumes a dedicated ECR publishing role through OIDC. The publish job builds each missing commit-specific tag once and scans the resulting images before uploading them. A retry can complete a partial release by skipping immutable tags already present. Terraform resolves the two tags to image digests. Its AWS plan uses a separate read-only role in the infrastructure repository. [Image workflow](.github/workflows/build.yml) · [Terraform plan workflow](https://github.com/MP-30/Claim-Sense-Terraform/blob/main/.github/workflows/plan.yml)

AWS staging verified public TLS, the signed-out Cognito page, ECS health, the deployed Lambda image, and both enabled SQS event mappings on 17 December 2026. LocalStack verified the integrated claim flow. For the next AWS acceptance run, submit a synthetic claim, wait for adjuster review, replace the ECS task, and verify that approval uses the original thread and retains its S3 documents and audit history. [AWS staging lifecycle](infra.md#3-aws-deployment)

## Security checks and release flow

```mermaid
flowchart TD
    Dependabot["Dependabot daily uv checks"] -->|Dependency update| PR["Pull request"]
    PR --> Checks["PR or push to main"]
    Checks --> Tests["Application tests"]
    Checks --> Audit["pip-audit<br/>Locked Python dependencies"]
    Checks --> SAST["CodeQL<br/>Python source"]
    Checks --> Build["Build app and worker images"]
    SAST --> Findings["GitHub code scanning alerts"]
    Manual["Manual publish on main"] -->|GitHub OIDC publisher role| Tags{"Any ECR tags missing?"}
    Tags -->|Yes| ReleaseBuild["Build each missing image once<br/>Load it into local Docker"]
    ReleaseBuild --> Gate{"Trivy scans pass<br/>for every new image?"}
    Gate -->|No| Blocked["Fail the job before any push"]
    Gate -->|Yes| Push["Push the scanned images"]
    Push --> ECR[("Amazon ECR")]
    ECR --> Digests["Record tags and digests"]
    Tags -->|No| Digests
    Digests --> Plan["Terraform plan resolves tags to digests"]
```

The dependency audit exports pinned versions from `uv.lock`. CodeQL analyzes Python source without a build step and uploads findings to GitHub. Dependabot version checks read the root `uv` project and propose updates to the lockfile. Dependabot alerts and security update PRs depend on separate repository settings. [Dependency audit](.github/workflows/ci.yml) · [CodeQL workflow](.github/workflows/codeql.yml) · [Dependabot configuration](.github/dependabot.yml)

The publish job runs Trivy 0.77.0 with the OS and application package scanners. Any HIGH or CRITICAL finding or scanner error blocks every new push in that run. CI and CodeQL remain independent of the manual publish job. [Image workflow](.github/workflows/build.yml)

### Image security fixes

The base images bundled `setuptools` 70.3.0 inside `pip`. The package was outside the application lockfile, so the finding surfaced in the image scan. The Dockerfile removes the unused system `pip` installation and the `ensurepip` bundle, while `uv` still installs the locked dependencies. A rebuild and rescan cleared `CVE-2025-47273` from both images. [setuptools advisory](https://github.com/pypa/setuptools/security/advisories/GHSA-5rjg-fvgr-3xxf)

The worker had 30 HIGH Amazon Linux findings with vendor fixes. The ECS image had 47 HIGH Debian findings without fixed versions listed by Trivy. Both targets now share the Python 3.14 Amazon Linux 2023 stage with OS updates pinned to `2023.12.20261209`. The ECS target clears the inherited Lambda entrypoint so it starts Uvicorn by default and accepts the Streamlit command override. The worker retains its Lambda entrypoint. [Dockerfile](Dockerfile)

On 13 December 2026, both rebuilt images passed the local Trivy release policy with **0 HIGH and 0 CRITICAL** findings. FastAPI passed its health check with disposable PostgreSQL 18, Streamlit passed its health check using the ECS command override, and the Lambda handler and checkpoint driver loaded as a non-root user.

### orjson dependency incident

On 11 December 2026, the dependency audit failed on four advisories in `orjson` 3.13.0 (`PYSEC-2026-4403` through `PYSEC-2026-4406`). The package entered the lockfile through `langgraph-checkpoint-postgres`, `langgraph-sdk`, and `langsmith`. The researchers reported no patched upstream release at the time, so the project adopted their temporary `meteorjson` fork. Its published maintenance window ends on 31 May 2027. [Upstream disclosure and migration guidance](https://blog.trailofbits.com/2026/12/10/unpatched-critical-vulnerabilities-in-orjson/)

The `uv` configuration excludes the upstream distribution. The compatibility shim lets dependencies keep importing `orjson`. The Lambda Dockerfile registers the virtual environment as a site directory so the base image's Python interpreter loads the shim at startup. The follow-up audit found no known vulnerabilities. All 10 tests passed, including the integration tests against disposable PostgreSQL 18. Both rebuilt images loaded the shim with the upstream distribution absent. [uv configuration](pyproject.toml) · [Dockerfile](Dockerfile)
