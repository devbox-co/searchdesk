FROM debian:trixie-slim
RUN apt-get update -qq && apt-get install --no-install-recommends -y chromium-headless-shell python3 \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd -g 10001 renderer && useradd -u 10001 -g renderer -M renderer \
    && install -d -o renderer -g renderer -m 0750 /render \
    && install -o renderer -g renderer -m 0640 /dev/null /render/.keep
COPY renderer.py /usr/local/lib/searchdesk-renderer.py
ENV HOME=/tmp
USER renderer
CMD ["/usr/bin/python3", "/usr/local/lib/searchdesk-renderer.py"]
