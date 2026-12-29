FROM python:3.12-alpine

RUN addgroup -S fugue && adduser -S -G fugue -H -s /sbin/nologin fugue

WORKDIR /app
COPY --chown=fugue:fugue fugue_relay.py /app/fugue_relay.py
# Tunnel ownership must outlive the container: mount a volume here.
RUN mkdir /data && chown fugue:fugue /data && chmod 700 /data
VOLUME /data

ENV FUGUE_RELAY_HOST=0.0.0.0
ENV FUGUE_RELAY_PORT=8765
ENV FUGUE_RELAY_STATE_FILE=/data/tunnels.json

USER fugue

EXPOSE 8765
ENTRYPOINT ["python3", "-u", "/app/fugue_relay.py"]
