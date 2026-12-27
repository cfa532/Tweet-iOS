#!/bin/sh
# Compiles the upload time limit with its tests for this Mac and runs them.
set -e
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
xcrun swiftc -swift-version 6 -parse-as-library -o "$out/tests" \
    Sources/Core/UploadTimeout.swift TweetTests/Core/UploadTimeoutTests.swift
"$out/tests"
