FROM node:22-bookworm AS node-runtime
FROM python:3.12-bookworm AS benchmark

ENV DEBIAN_FRONTEND=noninteractive

# The task shipped with this benchmark targets a Debian-family system and
# needs a real Ansible runtime for an agent to validate its result. The image
# deliberately contains no Docker client or socket.
COPY --from=node-runtime /usr/local/bin/node /usr/local/bin/node
COPY --from=node-runtime /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/npm
RUN ln -s /usr/local/lib/node_modules/npm/bin/npm-cli.js /usr/local/bin/npm \
    && ln -s /usr/local/lib/node_modules/npm/bin/npx-cli.js /usr/local/bin/npx

COPY ai-agents-test/debian.sources /etc/apt/sources.list.d/debian.sources
RUN apt-get -o Acquire::Retries=3 update \
    && apt-get install --yes --no-install-recommends \
        bash=5.2.15-2+b13 \
        ca-certificates=20250419~deb12u2 \
        curl=7.88.1-10+deb12u15 \
        git=1:2.39.5-0+deb12u3 \
        jq=1.6-2.1+deb12u3 \
        python3=3.11.2-1+b1 \
        sudo=1.9.13p3-1+deb12u4 \
    && rm -rf /var/lib/apt/lists/*

ENV PATH="/opt/ansible/bin:${PATH}"
COPY ansible-setup/requirements.txt /opt/ansible-requirements.txt
ARG ANSIBLE_POSIX_VERSION=2.2.2
RUN set -eu; \
    python -m venv /opt/ansible; \
    python -m pip install --no-cache-dir --no-deps -r /opt/ansible-requirements.txt; \
    python -m pip check; \
    archive="ansible-posix-${ANSIBLE_POSIX_VERSION}.tar.gz"; \
    curl --fail --silent --show-error --location --retry 3 --proto '=https' --proto-redir '=https' \
        "https://galaxy.ansible.com/api/v3/plugin/ansible/content/published/collections/artifacts/${archive}" \
        --output "/tmp/${archive}"; \
    printf '%s  %s\n' '00a58c5d804c9adc99c3c3dc1b9f2246f4bb5f7337941440e0956f0e31c3b82b' "/tmp/${archive}" | sha256sum --check; \
    ansible-galaxy collection install --no-deps --collections-path /usr/share/ansible/collections "/tmp/${archive}"; \
    rm "/tmp/${archive}"

ARG CRUSH_VERSION=0.104.0
RUN set -eu; \
    case "$(dpkg --print-architecture)" in \
        amd64) crush_arch=x86_64; checksum=e18659eaa503183c8e9bb30931c493d0384dd28a0b18c644e38313507bc2a405 ;; \
        arm64) crush_arch=arm64; checksum=f89ae37cb2dd525692c324f8c6010ff19e1fd11eddf9a0228677e0270b5cdbc0 ;; \
        *) echo "Unsupported benchmark architecture" >&2; exit 1 ;; \
    esac; \
    archive="crush_${CRUSH_VERSION}_Linux_${crush_arch}"; \
    curl --fail --silent --show-error --location --retry 3 \
        "https://github.com/charmbracelet/crush/releases/download/v${CRUSH_VERSION}/${archive}.tar.gz" \
        --output /tmp/crush.tar.gz; \
    printf '%s  %s\n' "$checksum" /tmp/crush.tar.gz | sha256sum --check; \
    tar -xOzf /tmp/crush.tar.gz "${archive}/crush" > /usr/local/bin/crush; \
    chmod 0755 /usr/local/bin/crush; \
    rm /tmp/crush.tar.gz

WORKDIR /opt/benchmark-cli
COPY ai-agents-test/package.json ai-agents-test/package-lock.json ./
RUN set -eu; \
    case "$(dpkg --print-architecture)" in \
        amd64) npm_arch=x64-baseline ;; \
        arm64) npm_arch=arm64 ;; \
        *) echo "Unsupported benchmark architecture" >&2; exit 1 ;; \
    esac; \
    npm ci --include=optional --ignore-scripts --no-audit --no-fund --cache /tmp/benchmark-npm-cache; \
    opencode="node_modules/@opencode/cli-linux-${npm_arch}/bin/opencode"; \
    kilo="node_modules/@kilocode/cli-linux-${npm_arch}/bin/kilo"; \
    test -x "$opencode"; \
    test -x "$kilo"; \
    ln -s "/opt/benchmark-cli/$opencode" /usr/local/bin/opencode; \
    ln -s "/opt/benchmark-cli/$kilo" /usr/local/bin/kilo; \
    rm -rf /tmp/benchmark-npm-cache

RUN opencode --version \
    && crush --version \
    && kilo --version \
    && ansible-playbook --version >/tmp/ansible-version 2>&1 \
    && cat /tmp/ansible-version \
    && rm -f /tmp/ansible-version

WORKDIR /work
COPY ai-agents-test/scripts/ /app/scripts/

ENTRYPOINT ["node", "/app/scripts/worker.mjs"]

FROM benchmark AS workspace-acceptance
RUN apt-get -o Acquire::Retries=3 update \
    && apt-get install --yes --no-install-recommends \
        openssh-client=1:9.2p1-2+deb12u10 \
        openssh-server=1:9.2p1-2+deb12u10 \
    && rm -rf /var/lib/apt/lists/* /etc/ssh/ssh_host_*_key*

FROM benchmark AS final
