# py-slvs 1.0.6 with this repository's patch (third_party/py-slvs/README.md), built as a wheel in a stage of its own so the
# compilers stay out of the final image. Same base and Python as the final stage, so the wheel fits it.
FROM mambaorg/micromamba:1.5-bookworm AS py-slvs
RUN micromamba install -y -n base -c conda-forge python=3.11 pip c-compiler cxx-compiler binutils patch patchelf && \
    micromamba clean --all --yes
ARG MAMBA_DOCKERFILE_ACTIVATE=1
COPY third_party/py-slvs /tmp/py-slvs
RUN bash /tmp/py-slvs/build_wheel.sh python /tmp/wheels

FROM mambaorg/micromamba:1.5-bookworm

COPY environment.yml /tmp/environment.yml
RUN micromamba install -y -n base -f /tmp/environment.yml && \
    micromamba clean --all --yes

ARG MAMBA_DOCKERFILE_ACTIVATE=1

COPY --from=py-slvs /tmp/wheels /tmp/wheels
RUN pip install --no-deps --no-cache-dir /tmp/wheels/py_slvs-1.0.6+didsa.2-*.whl && \
    python -c "import importlib.metadata as m; v = m.version('py_slvs'); assert v == '1.0.6+didsa.2', v"

WORKDIR /app
COPY app ./app
COPY tests ./tests

CMD ["python", "-m", "uvicorn", "app.main:app", "--host", "0.0.0.0", "--port", "8000"]
