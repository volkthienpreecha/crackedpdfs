# AWS Lambda image: the Rust binary, Pdfium, libtorch, the VGG16 weights and the Node handler.
#
# Build it from this folder with the parent as the context, because the handler imports ../path-utils:
#   docker build --platform linux/amd64 -f Dockerfile -t confusion-matrix-layer ..

# Built on the same system as the Lambda image, so that the binary finds the C library it expects.
FROM public.ecr.aws/amazonlinux/amazonlinux:2023 AS rust-builder

RUN dnf install -y gcc-c++ openssl-devel pkgconf-pkg-config tar gzip unzip && dnf clean all

# tch 0.28 builds only against libtorch 2.16, and pdfium-render 0.8.36 expects Pdfium 7350.
RUN curl -fsSL -o /tmp/libtorch.zip \
      "https://download.pytorch.org/libtorch/cpu/libtorch-shared-with-deps-2.16.0%2Bcpu.zip" && \
    unzip -q /tmp/libtorch.zip -d /opt && \
    rm /tmp/libtorch.zip

RUN mkdir -p /opt/pdfium /opt/ml/weights && \
    curl -fsSL "https://github.com/bblanchon/pdfium-binaries/releases/download/chromium%2F7350/pdfium-linux-x64.tgz" | \
      tar -xz -C /opt/pdfium && \
    curl -fsSL -o /opt/ml/weights/vgg16.ot \
      "https://github.com/LaurentMazare/tch-rs/releases/download/mw/vgg16.ot"

RUN curl -fsSL https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain 1.89.0
ENV PATH="/root/.cargo/bin:${PATH}"
ENV LIBTORCH=/opt/libtorch
ENV LD_LIBRARY_PATH=/opt/libtorch/lib

WORKDIR /build
COPY confusion-matrix-layer/rust/ .
RUN cargo build --release --locked

# The Lambda runtime provides the AWS SDK, so it is left out of the bundle.
FROM public.ecr.aws/docker/library/node:24-slim AS handler-builder

WORKDIR /build
COPY path-utils.ts .
COPY confusion-matrix-layer/*.ts confusion-matrix-layer/
RUN npx --yes esbuild@0.28.2 confusion-matrix-layer/aws-lambda-handler.ts \
      --bundle --platform=node --target=node24 --format=cjs "--external:@aws-sdk/*" \
      --outfile=dist/aws-lambda-handler.js

FROM public.ecr.aws/lambda/nodejs:24

COPY --from=rust-builder /opt/libtorch/lib /opt/libtorch/lib
# Included so the first request does not have to download 528 MB.
COPY --from=rust-builder /opt/ml/weights /opt/ml/weights
COPY --from=rust-builder /opt/pdfium/lib/libpdfium.so /opt/confusion-matrix/
COPY --from=rust-builder /build/target/release/noise_stuffy_layer /opt/confusion-matrix/

# cli-executor.ts finds the binary through the first variable, and adds the folders of all three to
# the library path.
ENV CONFUSION_MATRIX_BINARIES_DIR=/opt/confusion-matrix
ENV PDFIUM_DYNAMIC_LIB_PATH=/opt/confusion-matrix/libpdfium.so
ENV LIBTORCH=/opt/libtorch
ENV NOISE_LAYER_WEIGHTS_PATH=/opt/ml/weights/vgg16.ot

# Fail the build, not the first request, if a shared library is missing.
RUN ! LD_LIBRARY_PATH=/opt/libtorch/lib ldd /opt/confusion-matrix/noise_stuffy_layer | grep "not found"

COPY --from=handler-builder /build/dist/aws-lambda-handler.js ${LAMBDA_TASK_ROOT}/

CMD ["aws-lambda-handler.handler"]
