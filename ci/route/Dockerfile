# ci-route service (ci/route/service.py, stacks/ci-route): starts each listed
# repo's GitHub workflows when the Forgejo webhook reports a push.
# Built off-infra by .github/workflows/build-ci-route.yml (ADR-0002).
# Renovate moves the FROM line, as for images/job-runtime.
FROM python:3.15-alpine3.24@sha256:8dd93c7c85ffa0a934cdbc771f47a0ed90866abb0a0a06ecc3a158764db1d9f1

# pip goes once PyYAML is in: nothing installs at runtime (see images/job-runtime).
RUN pip install --no-cache-dir --disable-pip-version-check PyYAML==6.0.3 \
    && pip uninstall -y pip

COPY ci_route.py rules.py service.py /app/
WORKDIR /app
USER 65534
EXPOSE 8080
CMD ["python3", "-u", "/app/service.py"]
