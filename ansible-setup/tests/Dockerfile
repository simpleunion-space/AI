ARG BASE_IMAGE=python:3.12-bookworm
FROM python:3.12-bookworm AS ca-bundle
FROM ${BASE_IMAGE}

ENV PATH="/opt/ansible/bin:${PATH}"
ENV ANSIBLE_CONFIG=/ansible-setup/ansible.cfg
ENV ANSIBLE_NOCOLOR=1

COPY tests/apt/ /opt/ansible-test-apt/
# The Ubuntu base does not contain ca-certificates before installation.
COPY --from=ca-bundle /etc/ssl/certs/ca-certificates.crt /opt/ansible-test-apt/bootstrap-ca-certificates.crt
RUN set -eu; \
    . /etc/os-release; \
    apt_options="-o Dir::Etc::sourcelist=/opt/ansible-test-apt/${VERSION_CODENAME}.sources -o Dir::Etc::sourceparts=- -o Acquire::https::CaInfo=/opt/ansible-test-apt/bootstrap-ca-certificates.crt"; \
    apt-get $apt_options -o APT::Update::Error-Mode=any update; \
    xargs -r apt-get $apt_options install -y --no-install-recommends < "/opt/ansible-test-apt/${VERSION_CODENAME}.packages"; \
    rm -rf /var/lib/apt/lists/*

WORKDIR /ansible-setup
COPY requirements.txt ./
RUN python3 -m venv /opt/ansible \
    && python -m pip install --no-cache-dir --no-deps -r requirements.txt \
    && python -m pip check
COPY . ./

CMD ["bash", "/ansible-setup/tests/smoke.sh"]
