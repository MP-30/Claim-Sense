# ClaimSense

ClaimSense reviews synthetic motor insurance claims. A model reads the claim form, surveyor’s report and optional police report, then checks the loss against retrieved policy clauses. Python calculates the payout and routes the claim to automatic approval, an adjuster or the Special Investigation Unit (SIU). Every recommended rejection requires a human decision.

The Streamlit portal shows reviewers the survey line items, deductions, policy clauses and fraud signals behind each recommendation. FastAPI runs samples and resumes human reviews. With queued uploads enabled, Lambda runs the initial LangGraph workflow, and PostgreSQL 18 stores claim records, audit events and checkpoints. In the restart test, an adjuster resumed the same claim after the API process was replaced and approved ₹90,000 with one finalization event. [System design](Design.md)

**AWS staging status.** The Mumbai portal was deployed, verified, and taken offline on 17 December 2026. Use Docker Compose or LocalStack for a live demo. [Staging verification and teardown](infra.md#3-aws-deployment)

## Evaluation results

One live run on **20 labelled synthetic claims** produced the following results. Twelve claims received an immediate simulated review.

| Measure | Result |
| --- | --- |
| Route and recommendation accuracy | 19/20 each (95%) |
| SIU referrals | All 4 labelled cases referred, with 0 false referrals |
| Assessed payout accuracy | 14/14 labelled amounts within ₹1 |
| Mean active processing time through final decision | 16.03 seconds, excluding human waiting time |
| Mean estimated API cost through final decision | ₹0.1371 per claim |

**One paid-use claim was routed incorrectly.** `CLM-1015` was automatically approved for ₹10,200. Intake captured the paid ride, but retrieval omitted the vehicle-use exclusion. The expected outcome was adjuster review with a rejection recommendation. [Scorecard and methodology](evals/scorecards/2026-11-23.md) · [Per-claim results](evals/scorecards/2026-11-23.csv)

## Run locally with Docker Compose

From the project root, create the local data directory and start PostgreSQL, FastAPI and Streamlit. To process claims with the model, first create a local `.env` from `.env.example`, set `OPENAI_API_KEY`, and follow the [demo dataset setup](#seed-the-demo-dataset).

```bash
mkdir -p data
docker compose up --build --wait
docker compose ps
```

| Browser page | What you can do |
| --- | --- |
| [ClaimSense portal](http://127.0.0.1:8501) | Submit claims, work the review queues, and inspect decisions and audit history. |
| [Swagger UI](http://127.0.0.1:8000/docs) | Explore and call the FastAPI endpoints directly. |

The portal runs in Streamlit viewer mode, which hides the default Deploy button. If you previously started only the database and API, bring up the portal with `docker compose up --build --wait ui`.

Check the API and database version from the terminal.

```bash
curl --fail http://127.0.0.1:8000/health
docker compose exec db sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "SHOW server_version;"'
```

FastAPI initializes the claim and checkpoint tables on startup. PostgreSQL data persists in the `postgres-data` volume. The API mounts the repository's `data/` directory for policy wording, uploads, and sample documents.

On LocalStack Pro, Streamlit uploads each PDF to private S3 using a presigned URL. With the Lambda worker deployed, FastAPI confirms the upload, queues its claim ID in SQS and returns HTTP 202. The portal polls while Lambda reads the PDFs and processes the claim. [Infrastructure and upload flow](infra.md)

## Seed the demo dataset

From the project root, start PostgreSQL and run the generator on the host with `uv` and Python 3.14. It uses the database settings in `.env`. The default settings connect to the published Compose database port.

```bash
docker compose up -d --wait db
uv run --locked python -m scripts.generate_data
```

The generator seeds 25 policies, 13 garages and five prior claims. It writes the PDFs for 20 scenarios under `data/sample_claims/` and their expected outcomes to `data/eval_labels.csv`. Reruns refresh the supplied fixtures and preserve submitted claims, reviews, uploads and audit history. Data setup works without an OpenAI key.

For model-backed processing, the images include Shivank Agrawal’s fictional policy wording from `data/policy_wording.md`. Set `OPENAI_API_KEY` for the API.

## Submit and review a claim

1. Open **Submit claim**. Upload the claim form, surveyor report, and optional police FIR as PDFs, or choose **Run a sample**. A new upload on LocalStack with the worker deployed opens its claim record and refreshes while the status is **Queued** or **Processing**. Sample runs and uploads in the default Docker Compose setup run during the API request.
2. Open **Claims** and choose **Adjuster review** or **SIU investigation**. Each claim shows the coverage decision, retrieved policy clauses, survey line items and their depreciation rules, deductible, fraud signals and audit trail.
3. Open a pending claim. Cognito supplies the reviewer name when signed in. In local unauthenticated mode, enter your name. Submit an approval or rejection. Add notes when overriding the AI recommendation. The portal displays the final payout and decision letter after the API saves the decision.
4. Open **Manager dashboard** for both queue sizes and the share of all claims approved automatically. Select a claim to inspect its decision and audit history.

## Verify document extraction (M2)

After generating the samples, run the intake check from the project root. It uses the configured OpenAI model and needs Poppler’s `pdftotext` on the host. A complete run sends 20 claim forms, 20 surveys and four FIRs for extraction and incurs API usage charges.

```bash
uv run --locked python -m evals.check_intake
```

For a single case, append its ID, for example `CLM-1014`. The command checks normalized dates, times and amounts against the fixture, compares survey item categories and amounts, and sums the extracted items against the total read directly from each PDF. It prints a result for each claim and exits with a nonzero status if any requested claim fails or cannot be checked. It does not submit claims or modify the database.

## Run the claim review integration test

With Docker running, run this from the project root.

```bash
uv run --locked python -m unittest discover -s tests -v
```

The suite seeds a disposable PostgreSQL 18 database and runs FastAPI and LangGraph with mocked OpenAI responses. It verifies automatic approval of `CLM-1001` for ₹12,050, adjuster review and human rejection of `CLM-1014` under `EXC-4`, the supported breakdown exclusion for `CLM-1016`, and the pending SIU referral for `CLM-1019`. It also repeats the seed after human review and checks that the uploaded PDFs, decision letter and audit history survive. The portal tests exercise Streamlit over HTTP, replace the API process while `CLM-1008` is pending, and verify the saved approval on the same thread. Docker removes the disposable databases on exit.

## Run the 20-claim scorecard (M5)

Use a dedicated seeded demo database with the policy wording, sample PDFs, labels and a configured model key. The evaluator reprocesses the sample IDs. The following command also simulates an immediate review of every pending claim and writes a timestamped CSV under `evals/`.

```bash
uv run --locked python -m evals.run_evals --resume
```

Omit `--resume` to stop at the first pause or automatic settlement. Use `--output PATH` to select a new results file. The CSV preserves the original prediction, assessed amount, routing reasons, initial processing time and cost. With simulated reviews it also records resume time, incremental cost, and the two phases combined. Setup, shared policy indexing and human waiting time are outside the per-claim measurements. [Measured scorecard](evals/scorecards/2026-11-23.md)

## Project layout

```text
Claim-Sense/
├── src/claim_sense/
│   ├── main.py             FastAPI app and router registration
│   ├── lambda_worker.py    SQS and dead-letter queue handler
│   ├── api/                HTTP endpoints
│   ├── core/               Configuration
│   ├── db/                 Persistence
│   ├── domain/             Payout and routing rules
│   ├── integrations/       Model client and S3 document access
│   ├── models/             SQLAlchemy table mappings
│   ├── schemas/            Pydantic models
│   ├── services/           Claim intake, coverage, and review
│   └── workflows/          LangGraph orchestration
├── data/                   Local policy and demo data
├── evals/                  Evaluation commands
├── scripts/                Dataset and claim commands
├── tests/
├── ui/                     Streamlit portal
├── Dockerfile
├── docker-compose.yml
└── pyproject.toml
```

## Run the API with hot reload

To run the API in your local Python environment with reload, stop the Compose API if it is using port 8000, then start just the database.

```bash
docker compose up -d --wait db
uv sync --locked
uv run fastapi dev
```

See `.env.example` for local defaults. Set `POSTGRES_PORT` if port 5432 is in use. The host-run API uses the published port, and the API container uses `db:5432`. A host-run API can connect to another PostgreSQL instance through `DATABASE_URL`. The database image applies the configured username, password, and database name when it initializes a fresh volume.

## Map the course files

Destinations below are inside `src/claim_sense/`.

| Course file | Destination |
| --- | --- |
| `app/config.py` | `core/config.py` |
| `app/schemas.py` | `schemas/schemas.py` |
| `app/db.py` | `models/models.py`, `db/session.py`, and `db/repository.py` |
| `app/rules.py` | `domain/rules.py` |
| `app/llm.py` | `integrations/llm.py` |
| `app/intake.py` | `services/intake.py` |
| `app/policy_rag.py` | `services/policy_rag.py` |
| `app/judgments.py` | `services/judgments.py` |
| `app/service.py` | `services/service.py` |
| `app/graph.py` | `workflows/graph.py` |
| `app/api.py` | `api/claims.py` for route functions |

Use `claim_sense.*` imports when moving the remaining course code.

## Build and publish the AWS images

Pull requests and pushes to `main` run the application tests and build the `app` and `worker` Dockerfile targets for `linux/amd64`. Both targets share a patched Amazon Linux 2023 base and include the fictional policy wording. [Application tests](.github/workflows/ci.yml) · [Dockerfile](Dockerfile) · [Image workflow](.github/workflows/build.yml)

1. Set the backend repository variable `AWS_ECR_PUSH_ROLE_ARN` to the ARN of the ECR publishing role. Its GitHub OIDC trust is scoped to this repository’s `main` branch. The role needs ECR push and manifest-read permissions for the `claimsense` repository, plus the ECR login permission.
2. In GitHub, open **Actions → Build release images → Run workflow**. Select `main` and check **Push both images to Claim-Sense ECR**. The workflow builds each missing image once and loads it into Docker. Trivy scans the local images for HIGH and CRITICAL vulnerabilities in OS and application packages. Only after every scan passes does the job push those same images to ECR. Retries skip immutable tags already present.
3. Copy the published `app-<commit-sha>` and `worker-<commit-sha>` tags from the run summaries into `image_tag` and `worker_image_tag` in the Terraform repository’s `CLAIMSENSE_TFVARS_JSON`. Each summary also shows the ECR digest.

On 17 December 2026, the Mumbai staging deployment passed its HTTPS health check and showed the Cognito sign-in form to a signed-out visitor. Lambda was active on the intended image with both SQS mappings enabled. The complete synthetic upload-to-review flow was verified in LocalStack. Use the infrastructure guide for the AWS staging lifecycle and the Terraform runbook for deployment and teardown. [Infrastructure overview](infra.md#3-aws-deployment) · [Terraform deployment guide](https://github.com/MP-30/Claim-Sense-Terraform#aws-deployment)

## Dependency, code, and image security

| Check | What it does |
| --- | --- |
| [Dependency audit](.github/workflows/ci.yml) | Runs `pip-audit` against the pinned Python dependencies exported from `uv.lock`. Known vulnerabilities fail the CI job. |
| [CodeQL](.github/workflows/codeql.yml) | Scans Python source on pull requests, pushes to `main`, and manual runs. GitHub shows the findings under **Security and quality → Code scanning**. |
| [Dependabot](.github/dependabot.yml) | Checks the root `uv` project daily and opens dependency update PRs. Enable alerts and security update PRs separately in **Settings → Advanced Security**. |
| [Trivy](.github/workflows/build.yml) | Scans each newly built release image. A scan failure blocks all new pushes for that run. |

The first dependency audit failed on four advisories in transitive `orjson` 3.13.0. The lockfile now uses `meteorjson` and its LangGraph compatibility shim. Use `uv` 0.13.5 or later locally. CI and both Docker builds use 0.13.5. [Incident and verification notes](Design.md#orjson-dependency-incident)

Trivy found `setuptools` 70.3.0 bundled inside the base images’ `pip` (`CVE-2025-47273`). The Dockerfile removes `pip` and the `ensurepip` bundle because builds use `uv`. Both images passed the local Trivy release policy with **0 HIGH and 0 CRITICAL** findings on 13 December 2026 after moving the ECS image to the patched Amazon Linux base. [Image security fixes and verification](Design.md#image-security-fixes)

Trivy runs inside the manual publish job. Application CI and CodeQL run separately, so confirm they passed for the commit you intend to publish. [Security and release flow](Design.md#security-checks-and-release-flow)
