# The original, to compare with:
#   docker build -t ink-oracle probe
#   docker run -d --name ink-run -v <work dir>:/t -v <this dir>:/p ink-oracle sleep infinity
#   docker exec ink-run bash /p/reference.sh /t/<corpus> 8 inkscape-patched
FROM ubuntu:22.04
ENV DEBIAN_FRONTEND=noninteractive
RUN sed -i 's/^# deb-src/deb-src/' /etc/apt/sources.list && apt-get update && \
    apt-get build-dep -y inkscape && \
    apt-get install -y git ninja-build xvfb ca-certificates libsoup2.4-dev libgtkspell3-3-dev
RUN git clone --depth 1 --recurse-submodules --shallow-submodules \
    https://github.com/nullmastermind/inkscape-for-trace /src
RUN mkdir -p /src/build && cd /src/build && \
    cmake -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local .. && \
    ninja -j12 && ninja install
# inkscape-patched: the same without the read of uninitialized palette entries
# (see "Differences" in the README), which makes results depend on chance.
RUN cd /src && grep -c 'findRGB(rgbpal, ncolor, rgb)' src/trace/quantize.cpp && \
    sed -i 's/findRGB(rgbpal, ncolor, rgb)/findRGB(rgbpal, indexes, rgb)/' src/trace/quantize.cpp && \
    cd build && ninja lib/libinkscape_base.so && \
    mkdir -p /opt/patched && cp lib/libinkscape_base.so /opt/patched/ && \
    printf '#!/bin/sh\nLD_LIBRARY_PATH=/opt/patched exec /usr/local/bin/inkscape "$@"\n' > /usr/local/bin/inkscape-patched && \
    chmod +x /usr/local/bin/inkscape-patched
