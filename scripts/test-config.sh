#!/usr/bin/env bash
# Pure-logic tests for Config parsing and geometry sanitizing.
# Compiles Config.swift with scripts/test-config.swift only — no app launch, no
# virtual display, no screen recording permission needed.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$(mktemp -t secondscreen-config-tests)"
TEST_LOG="$(mktemp -t secondscreen-config-test-log)"
trap 'rm -f "$BIN" "$TEST_LOG"' EXIT

swiftc -O "$ROOT/Sources/SecondScreen/VideoCodec.swift" \
    "$ROOT/Sources/SecondScreen/VideoEncoder.swift" \
    "$ROOT/Sources/SecondScreen/FMP4Muxer.swift" \
    "$ROOT/Sources/SecondScreen/Log.swift" \
    "$ROOT/Sources/SecondScreen/Config.swift" \
    "$ROOT/Sources/SecondScreen/GeometryCoordinator.swift" \
    "$ROOT/Sources/SecondScreen/AccessCodeStore.swift" \
    "$ROOT/scripts/test-config.swift" -o "$BIN"
SECONDSCREEN_LOG="$TEST_LOG" "$BIN"
