# Native dependencies only. The test process gets no network or build context.
FROM ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09
RUN apt-get -o Acquire::Retries=3 update -qq && \
    DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=3 install -yq --no-install-recommends \
      xvfb xauth libgtk-3-0t64 libasound2t64 libxtst6 libgbm1 libxss1 libnss3 libnspr4 libxshmfence1 libgl1 libdrm2 \
      libatspi2.0-0t64 libatk-bridge2.0-0t64 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 libcups2t64 \
      libdbus-1-3 libcairo2 libwebkit2gtk-4.1-0 libayatana-appindicator3-1 libpipewire-0.3-0 \
      librsvg2-2 libgl1-mesa-dri libvulkan1 fonts-dejavu-core && \
    rm -rf /var/lib/apt/lists/*
