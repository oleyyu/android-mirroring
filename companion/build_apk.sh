#!/bin/bash
# Build android-mirroring.apk (offline once the dependencies have been downloaded)
set -e
cd "$(dirname "$0")"
export JAVA_HOME="${JAVA_HOME:-/opt/homebrew/opt/openjdk@17}"
./gradlew "$@" :app:assembleRelease
cp app/build/outputs/apk/release/app-release.apk android-mirroring.apk
ls -l android-mirroring.apk
