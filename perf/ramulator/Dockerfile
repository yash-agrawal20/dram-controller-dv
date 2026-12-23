# Ramulator 2.1, pinned to the commit whose DDR4/HBM2 presets cfg/*.yaml cite (7bead6c).
# Built unmodified, in Linux, because the native Windows (MinGW) build needs source patches.
#   build:  wsl -d Ubuntu -e bash perf/ramulator/build_image.sh
#   run:    see perf/ramulator/smoke.sh (traces are mounted at /work)
FROM ubuntu:24.04
ARG DEBIAN_FRONTEND=noninteractive
ARG RAMULATOR_COMMIT=7bead6cb7c4b03e095c6d4769ae3181a8e0bf6da
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential cmake git ca-certificates python-is-python3 python3 python3-dev python3-pip \
        python3-venv python3-yaml \
    && rm -rf /var/lib/apt/lists/*
RUN git clone https://github.com/CMU-SAFARI/ramulator2.git /opt/ramulator2 \
    && git -C /opt/ramulator2 checkout ${RAMULATOR_COMMIT}
WORKDIR /opt/ramulator2
RUN mkdir -p build && cd build && cmake .. -DCMAKE_BUILD_TYPE=Release && make -j2
ENV PYTHONPATH=/opt/ramulator2/python
WORKDIR /work
