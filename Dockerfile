FROM ghcr.io/astral-sh/uv:0.13.5 AS uv

FROM public.ecr.aws/lambda/python:3.14 AS worker
# Apply the Amazon Linux release containing the worker's base-image security fixes.
RUN microdnf upgrade -y --releasever=2023.12.20261209 \
    && microdnf clean all
WORKDIR /var/task
COPY --from=uv /uv /usr/local/bin/uv
# uv handles installation. Remove pip and its bundled copy of vulnerable setuptools.
RUN uv pip uninstall --system --python /var/lang/bin/python3.14 pip \
    && rm -rf /var/lang/lib/python3.14/ensurepip/_bundled
ENV UV_PROJECT_ENVIRONMENT=/opt/claimsense \
    PATH="/opt/claimsense/bin:${PATH}" \
    PYTHONPATH="/opt/claimsense/lib/python3.14/site-packages" \
    CLAIMS_DATA_DIR=/var/task/data \
    CLAIMS_POLICY_INDEX_PATH=/tmp/claimsense-policy-index.json
COPY pyproject.toml uv.lock README.md ./
RUN --mount=type=cache,target=/root/.cache/uv,sharing=locked UV_HTTP_TIMEOUT=180 UV_LINK_MODE=copy uv sync --locked --no-dev --no-install-project
COPY src ./src
RUN --mount=type=cache,target=/root/.cache/uv,sharing=locked UV_HTTP_TIMEOUT=180 UV_LINK_MODE=copy uv sync --locked --no-dev --no-editable
# Process dependency .pth files when Lambda runs the base image interpreter.
RUN printf '%s\n' 'import site; site.addsitedir("/opt/claimsense/lib/python3.14/site-packages")' \
    > /var/lang/lib/python3.14/site-packages/claimsense-dependencies.pth
COPY data/policy_wording.md ./data/
CMD ["claim_sense.lambda_worker.handler"]

FROM python:3.14-slim AS app

WORKDIR /app

COPY --from=uv /uv /usr/local/bin/uv
# uv handles installation. Remove pip and its bundled copy of vulnerable setuptools.
RUN uv pip uninstall --system --python /usr/local/bin/python3.14 pip \
    && rm -rf /usr/local/lib/python3.14/ensurepip/_bundled
ENV PATH="/app/.venv/bin:${PATH}"

COPY pyproject.toml uv.lock README.md ./
RUN --mount=type=cache,target=/root/.cache/uv,sharing=locked UV_HTTP_TIMEOUT=180 UV_LINK_MODE=copy uv sync --locked --no-dev --no-install-project

COPY src ./src
RUN --mount=type=cache,target=/root/.cache/uv,sharing=locked UV_HTTP_TIMEOUT=180 UV_LINK_MODE=copy uv sync --locked --no-dev
COPY data/policy_wording.md ./data/
COPY ui ./ui

EXPOSE 8000 8501
CMD ["uvicorn", "claim_sense.main:app", "--host", "0.0.0.0", "--port", "8000"]
