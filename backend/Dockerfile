# WITH_SLICER=0 leaves OrcaSlicer and its libraries out (about 650 MB): `docker build --build-arg WITH_SLICER=0 backend`.
ARG WITH_SLICER=1

FROM mambaorg/micromamba:2-ubuntu24.04 AS orca
ARG WITH_SLICER
USER root
COPY install_orca.sh /tmp/install_orca.sh
RUN mkdir -p /opt/slicer && if [ "$WITH_SLICER" = 1 ]; then /tmp/install_orca.sh program /opt/slicer/orca; fi

FROM mambaorg/micromamba:2-ubuntu24.04
ARG WITH_SLICER
# The 2.x base images default to an unprivileged user; this image has always run as root.
USER root

# environment.yml installs everything, py-slvs included: the patched build (third_party/py-slvs/README.md) as a wheel from this
# repository's GitHub Release, checked against its sha256. Nothing is compiled here.
COPY environment.yml /tmp/environment.yml
# PIP_NO_CACHE_DIR: micromamba's pip step would leave its download cache in the image (`micromamba clean` clears only conda's).
RUN PIP_NO_CACHE_DIR=1 micromamba install -y -n base -f /tmp/environment.yml && \
    micromamba clean --all --yes

ARG MAMBA_DOCKERFILE_ACTIVATE=1

RUN python -c "import importlib.metadata as m; v = m.version('py_slvs'); assert v == '1.0.6+didsa.2', v"

# OrcaSlicer (AGPL-3.0, its licence and source note beside it) and the display libraries it loads, though it never opens a window.
# app/slicer looks for the program in ORCA_SLICER_DIR; without it the backend simply has no slicer.
ENV ORCA_SLICER_DIR=/opt/slicer/orca
COPY install_orca.sh /tmp/install_orca.sh
RUN if [ "$WITH_SLICER" = 1 ]; then /tmp/install_orca.sh image-libs; fi && rm /tmp/install_orca.sh
COPY --from=orca /opt/slicer /opt/slicer
RUN if [ "$WITH_SLICER" = 1 ]; then ! ldd /opt/slicer/orca/bin/orca-slicer | grep "not found"; fi

# numpy's own threads win nothing on matrices as small as this server's, and where several requests or processes run at once they wait for
# each other: 80 ms became minutes for an edit of a 3D sketch of 300 lines, four at a time on four processors.
ENV OPENBLAS_NUM_THREADS=1

WORKDIR /app
COPY app ./app
COPY tests ./tests

CMD ["python", "-m", "uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
