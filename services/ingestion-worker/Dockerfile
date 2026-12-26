# Build from the repository root (the worker shares code with the edge functions):
#   docker build -f services/ingestion-worker/Dockerfile -t peek-ingestion-worker .
FROM denoland/deno:2.1.4

WORKDIR /app
COPY supabase/functions/_shared supabase/functions/_shared
COPY services/ingestion-worker services/ingestion-worker
RUN rm -f services/ingestion-worker/.env* && rm -rf services/ingestion-worker/.evidence

WORKDIR /app/services/ingestion-worker
# Fetch and type-check dependencies at build time, so the container starts offline-ready.
RUN deno cache main.ts && deno check main.ts

USER deno
EXPOSE 8080
CMD ["run", "--allow-net", "--allow-env", "--allow-read", "--allow-sys=hostname", "main.ts"]
