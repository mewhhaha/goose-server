# Build the default release with ./build.sh first. Use build/ as the context.
FROM scratch
COPY --chmod=0555 arena /arena
COPY --chmod=0444 tools/goose-*/LICENSE /licenses/goose-to-wasm/
COPY --chmod=0444 tools/goose-*/native/runtime/LICENSE /licenses/goose/
COPY --chmod=0444 tools/wtime-*/LICENSE-* /licenses/wtime/
USER 65532:65532
STOPSIGNAL SIGTERM
ENTRYPOINT ["/arena", "--"]
CMD ["7777"]
