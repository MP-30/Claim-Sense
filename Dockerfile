FROM ghcr.io/astral-sh/uv:0.13.5 AS uv

FROM public.ecr.aws/lambda/python:3.14 AS runtime
# Apply the same pinned Amazon Linux security updates to both images.
RUN microdnf upgrade -y --releasever=2023.12.20261209 \
    && microdnf clean all
COPY --from=uv /uv /usr/local/bin/uv
# uv handles installation. Remove pip and its bundled copy of vulnerable setuptools.
RUN uv pip uninstall --system --python /var/lang/bin/python3.14 pip \
    && rm -rf /var/lang/lib/python3.14/ensurepip/_bundled

FROM runtime AS worker
WORKDIR /var/task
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

FROM runtime AS app
WORKDIR /app
# ECS starts Uvicorn by default and overrides the command for Streamlit.
ENTRYPOINT []
ENV PATH="/app/.venv/bin:${PATH}"

COPY pyproject.toml uv.lock README.md ./
RUN --mount=type=cache,target=/root/.cache/uv,sharing=locked UV_HTTP_TIMEOUT=180 UV_LINK_MODE=copy uv sync --locked --no-dev --no-install-project

COPY src ./src
RUN --mount=type=cache,target=/root/.cache/uv,sharing=locked UV_HTTP_TIMEOUT=180 UV_LINK_MODE=copy uv sync --locked --no-dev
COPY data/policy_wording.md ./data/
COPY ui ./ui

EXPOSE 8000 8501
CMD ["uvicorn", "claim_sense.main:app", "--host", "0.0.0.0", "--port", "8000"]
