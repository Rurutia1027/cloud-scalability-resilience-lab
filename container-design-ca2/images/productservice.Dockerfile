FROM eclipse-temurin:17-jre
ARG APP_VERSION=v1

# Non-root numeric UID so Kubernetes runAsNonRoot can verify it.
RUN groupadd --system --gid 10001 app && useradd --system --uid 10001 --gid app --no-create-home app
WORKDIR /app
COPY --chown=10001:10001 target/productservice-0.0.1-SNAPSHOT.jar app.jar

# Version is baked in the image and shown at /actuator/info (no code change).
# Secrets and URLs are NOT here; they are injected at runtime.
ENV INFO_APP_VERSION=${APP_VERSION} \
    MANAGEMENT_INFO_ENV_ENABLED=true \
    MANAGEMENT_ENDPOINTS_WEB_EXPOSURE_INCLUDE=health,info,prometheus
LABEL org.opencontainers.image.version=${APP_VERSION}

USER 10001:10001
EXPOSE 9090
ENTRYPOINT ["java", "-jar", "app.jar"]
