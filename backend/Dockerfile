FROM mambaorg/micromamba:1.5-bookworm

# environment.yml installs everything, py-slvs included: the patched build (third_party/py-slvs/README.md) as a wheel from this
# repository's GitHub Release, checked against its sha256. Nothing is compiled here.
COPY environment.yml /tmp/environment.yml
# PIP_NO_CACHE_DIR: micromamba's pip step would leave its download cache in the image (`micromamba clean` clears only conda's).
RUN PIP_NO_CACHE_DIR=1 micromamba install -y -n base -f /tmp/environment.yml && \
    micromamba clean --all --yes

ARG MAMBA_DOCKERFILE_ACTIVATE=1

RUN python -c "import importlib.metadata as m; v = m.version('py_slvs'); assert v == '1.0.6+didsa.2', v"

WORKDIR /app
COPY app ./app
COPY tests ./tests

CMD ["python", "-m", "uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
