# Use the default pinned build/ output as the context.
FROM scratch
ARG GAME=fps
COPY --chmod=0555 ${GAME} /match
COPY --chmod=0444 tools/goose-*/LICENSE /licenses/goose-to-wasm/
COPY --chmod=0444 tools/goose-*/native/runtime/LICENSE /licenses/goose/
COPY --chmod=0444 tools/wtime-*/LICENSE-* /licenses/wtime/
USER 65532:65532
STOPSIGNAL SIGTERM
ENTRYPOINT ["/match", "--", "serve"]
CMD ["7777"]
