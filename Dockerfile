# One Dockerfile, one stage per service. docker-compose.yml picks the stage.

# --- Common base: Python and the libraries the API needs ---------------------
FROM python:3.12-slim AS backend-base
WORKDIR /srv
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PYTHONPATH=/srv
# Copied before the code, so changing the code does not reinstall the libraries.
COPY backend/requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY backend/app ./app

# --- Tests: docker compose run --rm --build tests ----------------------------
FROM backend-base AS tests
COPY backend/requirements-dev.txt .
RUN pip install --no-cache-dir -r requirements-dev.txt
COPY backend/tests ./tests
CMD ["pytest", "-q", "-p", "no:cacheprovider", "tests"]

# --- Backend: the REST API, run as an unprivileged user ----------------------
FROM backend-base AS backend
RUN useradd --system --no-create-home appuser
USER appuser
EXPOSE 8000
HEALTHCHECK --interval=10s --timeout=3s --start-period=5s \
  CMD ["python", "-c", "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8000/api/health', timeout=2)"]
CMD ["uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]

# --- Frontend: nginx serves the page and forwards /api to the backend --------
FROM nginx:1.27-alpine AS frontend
COPY frontend/nginx.conf /etc/nginx/conf.d/default.conf
COPY frontend/index.html frontend/style.css frontend/app.js /usr/share/nginx/html/
EXPOSE 80
