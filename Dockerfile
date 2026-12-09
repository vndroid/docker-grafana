FROM golang:1.27-alpine3.24 AS go-builder

ARG TARGETOS
ARG TARGETARCH
ARG GO_BUILD_TAGS="oss"
ARG WIRE_TAGS="oss"

ENV VERSION=13.4.0

RUN set -eux \
    && apk add --no-cache binutils-gold bash gcc g++ make git binutils

WORKDIR /tmp/grafana

RUN set -eux \
    && git clone -b v${VERSION} --single-branch --depth=1 https://github.com/grafana/grafana.git . \
    && go mod download \
    && COMMIT_SHA=$(git rev-parse HEAD) \
    && BUILD_BRANCH=$(git rev-parse --abbrev-ref HEAD) \
    && GOOS=$TARGETOS GOARCH=$TARGETARCH make build-go GO_BUILD_TAGS=${GO_BUILD_TAGS} WIRE_TAGS=${WIRE_TAGS} \
    && strip "bin/${TARGETOS}/${TARGETARCH}/grafana" \
    && find /root -maxdepth 1 -type d -name ".*" ! -name "." ! -name ".." -exec rm -rf {} + \
    && rm -rf /go/pkg

FROM node:26-alpine3.24 AS js-builder

ARG JS_PNPM_BUILD_FLAG=build
ARG JS_PNPM_INSTALL_FLAG=--frozen-lockfile
ARG NO_SOURCEMAP=1

ENV NODE_ENV="production"
ENV NODE_OPTIONS="--max_old_space_size=8000"

WORKDIR /tmp/grafana

RUN set -eux \
    && apk add --no-cache bash make build-base git \
    && apk add --no-cache python3 py3-pip py3-setuptools py3-wheel

COPY --from=go-builder /tmp/grafana/package.json ./
COPY --from=go-builder /tmp/grafana/project.json ./
COPY --from=go-builder /tmp/grafana/nx.json ./
COPY --from=go-builder /tmp/grafana/pnpm-lock.yaml ./
COPY --from=go-builder /tmp/grafana/pnpm-workspace.yaml ./
COPY --from=go-builder /tmp/grafana/Makefile ./
COPY --from=go-builder /tmp/grafana/.citools/Variables.mk .citools/Variables.mk
COPY --from=go-builder /tmp/grafana/patches patches
COPY --from=go-builder /tmp/grafana/packages packages
COPY --from=go-builder /tmp/grafana/e2e-playwright e2e-playwright
COPY --from=go-builder /tmp/grafana/public public
COPY --from=go-builder /tmp/grafana/LICENSE ./
COPY --from=go-builder /tmp/grafana/conf/defaults.ini ./conf/defaults.ini

RUN set -eux \
    && PNPM_VERSION=$(node -p "require('./package.json').packageManager.split('@')[1].split('+')[0]") \
    && npm install -g "pnpm@${PNPM_VERSION}" \
    && pnpm install ${JS_PNPM_INSTALL_FLAG}

COPY --from=go-builder /tmp/grafana/tsconfig.json ./
COPY --from=go-builder /tmp/grafana/eslint.config.js ./
COPY --from=go-builder /tmp/grafana/.editorconfig ./
COPY --from=go-builder /tmp/grafana/.browserslistrc ./
COPY --from=go-builder /tmp/grafana/.prettierrc.js ./
COPY --from=go-builder /tmp/grafana/scripts scripts
COPY --from=go-builder /tmp/grafana/emails emails

RUN set -eux \
    && NO_SOURCEMAP="${NO_SOURCEMAP}" FRONTEND_BUILD_SCRIPT="${JS_PNPM_BUILD_FLAG}" make build-js \
    && find /root -maxdepth 1 -type d -name ".*" ! -name "." ! -name ".." -exec rm -rf {} +

FROM alpine:3.24

LABEL maintainer="Grafana Labs <hello@grafana.com>"
LABEL org.opencontainers.image.source="https://github.com/grafana/grafana"

ARG GF_UID="472"
ARG GF_GID="0"
ARG TARGETOS
ARG TARGETARCH

ENV PATH="/usr/share/grafana/bin:$PATH" \
    GF_PATHS_CONFIG="/etc/grafana/grafana.ini" \
    GF_PATHS_DATA="/var/lib/grafana" \
    GF_PATHS_HOME="/usr/share/grafana" \
    GF_PATHS_LOGS="/var/log/grafana" \
    GF_PATHS_PLUGINS="/var/lib/grafana/plugins" \
    GF_PATHS_PROVISIONING="/etc/grafana/provisioning"

WORKDIR $GF_PATHS_HOME

RUN set -eux \
    && apk add --no-cache ca-certificates bubblewrap curl tzdata musl-utils \
    && apk info -vv | sort;

# glibc support for alpine x86_64 only
# docker run --rm --env STDOUT=1 sgerrand/glibc-builder 2.40 /usr/glibc-compat > glibc-bin-2.40.tar.gz
ARG GLIBC_VERSION=2.40

RUN if grep -i -q alpine /etc/issue && [ `arch` = "x86_64" ]; then \
    curl -fsSL "https://dl.grafana.com/glibc/glibc-bin-$GLIBC_VERSION.tar.gz" | tar zxf - -C / \
    usr/glibc-compat/lib/ld-linux-x86-64.so.2 \
    usr/glibc-compat/lib/libc.so.6 \
    usr/glibc-compat/lib/libdl.so.2 \
    usr/glibc-compat/lib/libm.so.6 \
    usr/glibc-compat/lib/libpthread.so.0 \
    usr/glibc-compat/lib/librt.so.1 \
    usr/glibc-compat/lib/libresolv.so.2 && \
    mkdir /lib64 && \
    ln -s /usr/glibc-compat/lib/ld-linux-x86-64.so.2 /lib64; \
    fi

COPY --from=go-builder /tmp/grafana/conf ./conf

RUN if [ ! $(getent group "$GF_GID") ]; then \
    if grep -i -q alpine /etc/issue; then \
    addgroup -S -g $GF_GID grafana; \
    else \
    addgroup --system --gid $GF_GID grafana; \
    fi; \
    fi && \
    GF_GID_NAME=$(getent group $GF_GID | cut -d':' -f1) && \
    mkdir -p "$GF_PATHS_HOME/.aws" && \
    if grep -i -q alpine /etc/issue; then \
    adduser -S -u $GF_UID -G "$GF_GID_NAME" grafana; \
    else \
    adduser --system --uid $GF_UID --ingroup "$GF_GID_NAME" grafana; \
    fi && \
    mkdir -p "$GF_PATHS_PROVISIONING/datasources" \
    "$GF_PATHS_PROVISIONING/dashboards" \
    "$GF_PATHS_PROVISIONING/notifiers" \
    "$GF_PATHS_PROVISIONING/plugins" \
    "$GF_PATHS_PROVISIONING/access-control" \
    "$GF_PATHS_PROVISIONING/alerting" \
    "$GF_PATHS_LOGS" \
    "$GF_PATHS_PLUGINS" \
    "$GF_PATHS_HOME/data/plugins-bundled" \
    "$GF_PATHS_DATA" && \
    cp conf/sample.ini "$GF_PATHS_CONFIG" && \
    cp conf/ldap.toml /etc/grafana/ldap.toml && \
    chown -R "grafana:$GF_GID_NAME" "$GF_PATHS_DATA" "$GF_PATHS_HOME/.aws" "$GF_PATHS_LOGS" "$GF_PATHS_PLUGINS" "$GF_PATHS_PROVISIONING" "$GF_PATHS_HOME/data/plugins-bundled" && \
    chmod -R 777 "$GF_PATHS_DATA" "$GF_PATHS_HOME/.aws" "$GF_PATHS_LOGS" "$GF_PATHS_PLUGINS" "$GF_PATHS_PROVISIONING" "$GF_PATHS_HOME/data/plugins-bundled"

COPY --from=go-builder /tmp/grafana/bin/${TARGETOS}/${TARGETARCH}/grafana ./bin/
COPY --from=go-builder /tmp/grafana/packaging/docker/run.sh /usr/local/bin/
COPY --from=js-builder /tmp/grafana/dist/frontend ./public
COPY --chown=root:root --chmod=755 docker-entrypoint.sh /usr/local/bin/

RUN grafana server -v | sed -e 's/Version //' > /.grafana-version
RUN chmod 644 /.grafana-version

EXPOSE 3000

USER "$GF_UID"
ENTRYPOINT ["docker-entrypoint.sh"]
CMD ["run.sh"]
