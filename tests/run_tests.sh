#!/bin/bash
# Build the server from source and run the integration test suite.
set -e
DIR="$(cd "$(dirname "$0")" && pwd)"
exec python3 "$DIR/test_httpserver.py" -v "$@"
