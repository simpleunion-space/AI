FROM node:22-bookworm
COPY scripts/ /app/scripts/
COPY tests/mock-cli.mjs tests/mock-server.mjs /app/tests/
RUN chmod 0755 /app/tests/mock-cli.mjs \
    && for cli in opencode crush kilo; do ln -s /app/tests/mock-cli.mjs "/usr/local/bin/${cli}"; done
WORKDIR /work
ENTRYPOINT ["node", "/app/scripts/worker.mjs"]
