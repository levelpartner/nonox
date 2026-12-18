# The Arelle validator as a container: Cloudflare Containers or any container host.
# Build from the repository root, because the taxonomy packages have one home,
# docs/reference/bokslut/taxonomi/, shared with `npm run validate:ixbrl`:
#
#   docker build --platform linux/amd64 -f services/arelle-validator/Dockerfile -t nonox-arelle-validator .
#
# Dockerfile.dockerignore next to this file keeps the build context to what is copied below.
FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    HOST=0.0.0.0 \
    PORT=8787

WORKDIR /srv/arelle-validator

COPY services/arelle-validator/requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

COPY services/arelle-validator/arelle_validator ./arelle_validator
COPY services/arelle-validator/serve.py ./
# core.taxonomy_dir() reads the packages from ./taxonomy next to the service.
COPY docs/reference/bokslut/taxonomi/taxonomi-paket-*.zip ./taxonomy/

RUN useradd --system --uid 10001 --no-create-home validator
USER validator

EXPOSE 8787
CMD ["python", "serve.py"]
