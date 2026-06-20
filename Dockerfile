# Build the app bundle. `dart build cli` (not `dart compile exe`) is required
# because ndk ships build hooks; those hooks compile Rust, so the build stage
# needs a Rust toolchain too.
FROM dart:stable AS build

RUN apt-get update \
    && apt-get install -y --no-install-recommends curl ca-certificates build-essential \
    && rm -rf /var/lib/apt/lists/*
RUN curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
ENV PATH="/root/.cargo/bin:${PATH}"

WORKDIR /app
COPY pubspec.* ./
RUN dart pub get
COPY . .
RUN dart pub get --offline
RUN dart build cli --target bin/bridge_nostr_smtp.dart -o /build

# Runtime image: needs glibc (the bundle is dynamically linked) plus CA certs
# for outbound TLS (Blossom HTTPS, SMTP STARTTLS).
FROM debian:stable-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /build/bundle /app

CMD ["/app/bin/bridge_nostr_smtp"]
