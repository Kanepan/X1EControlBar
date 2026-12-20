#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d /tmp/yoga-check.XXXXXX)"
args=(-swift-version 5 -module-cache-path "$work/cache")
inc=/Library/Developer/CommandLineTools/usr/include/swift
if [[ -f "$inc/module.modulemap" && -f "$inc/bridging.modulemap" ]]; then
    touch "$work/empty.modulemap"
    echo "{\"version\":0,\"roots\":[{\"type\":\"file\",\"name\":\"$inc/module.modulemap\",\"external-contents\":\"$work/empty.modulemap\"}]}" > "$work/overlay.yaml"
    args+=(-vfsoverlay "$work/overlay.yaml")
fi
for suite in verify_estimator verify_yoga; do
    swiftc "${args[@]}" Sources/{Models,AutoGovernor,CpuPowerEstimator,YogaPower}.swift "Tests/$suite.swift" -o "$work/$suite"
    "$work/$suite"
done

if [[ $# == 2 ]]; then
    "$work/verify_yoga" "$1" "$2"
fi
