ARG UBUNTU_VERSION=24.04

# ---------------------------------------------------------------------------
FROM ubuntu:${UBUNTU_VERSION} AS awscli
ARG TARGETARCH
RUN apt-get update && \
    apt-get install -y --no-install-recommends ca-certificates curl unzip && \
    rm -rf /var/lib/apt/lists/*
RUN set -eu; \
    case "${TARGETARCH:-amd64}" in \
        amd64) arch=x86_64 ;; \
        arm64) arch=aarch64 ;; \
        *) echo "Unsupported arch: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-${arch}.zip" -o /tmp/awscliv2.zip; \
    unzip -q /tmp/awscliv2.zip -d /tmp; \
    /tmp/aws/install --install-dir /usr/local/aws-cli --bin-dir /usr/local/bin; \
    /usr/local/bin/aws --version

# ---------------------------------------------------------------------------
FROM ubuntu:${UBUNTU_VERSION}

RUN apt-get update && \
    apt-get upgrade -y && \
    apt-get install -y --no-install-recommends \
        jq && \
    rm -rf /var/lib/apt/lists/*

COPY --from=awscli /usr/local/aws-cli /usr/local/aws-cli
RUN ln -s /usr/local/aws-cli/v2/current/bin/aws /usr/local/bin/aws

# Non-root user
RUN groupadd --gid 65522 buildpiper && \
    useradd --uid 65522 \
            --gid 65522 \
            --create-home \
            --home-dir /home/buildpiper \
            --shell /bin/bash \
            buildpiper

RUN mkdir -p \
        /bp/data \
        /bp/execution_dir \
        /bp/workspace \
        /opt/buildpiper/shell-functions \
        /opt/buildpiper/data \
        /home/buildpiper/.aws && \
    chown -R buildpiper:buildpiper \
        /bp \
        /opt/buildpiper \
        /home/buildpiper

COPY --chown=buildpiper:buildpiper BP-BASE-SHELL-STEPS/ /opt/buildpiper/shell-functions/

# Variables build.sh reads (set per pipeline step):
#   SERVICE / SCHEDULER (true|false), SERVICES, SCHEDULER_RULES,
#   WAIT, MUTATION, ASSUME_ROLE + ACCOUNT_ID + ROLE_NAME, or AWS_PROFILE,
#   DEBUG. ECS_CLUSTER and the *_TASK_DEF_ARN values come from deploy.env.
ENV HOME=/home/buildpiper \
    AWS_PAGER="" \
    ACTIVITY_SUB_TASK_CODE=BP-ECS-DEPLOY \
    SLEEP_DURATION=0s

USER buildpiper
WORKDIR /home/buildpiper

RUN aws --version && jq --version

COPY --chown=buildpiper:buildpiper build.sh .
RUN chmod +x /home/buildpiper/build.sh

ENTRYPOINT ["./build.sh"]