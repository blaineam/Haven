#!/usr/bin/env bash
# The Foundation-only rules of "Recover details" with their own tests.
set -euo pipefail
P=$(mktemp -d); mkdir -p "$P/Sources/HavenLogicTests" "$P/Tests/T"
cp apple/HavenApp/{RecoverMatch,RecoverFlow,RecoverPace,RecoverSearch,VideoEncoderTargets}.swift "$P/Sources/HavenLogicTests/"
cp apple/HavenLogicTests/{RecoverMatchTests,RecoverFlowTests,RecoverSearchTests}.swift "$P/Tests/T/"
for f in "$P"/Tests/T/*.swift; do grep -q '@testable import HavenLogicTests' "$f" || sed -i '0,/^import XCTest/s//import XCTest\n@testable import HavenLogicTests/' "$f"; done
cat > "$P/Package.swift" <<'S'
// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "Logic", targets: [.target(name: "HavenLogicTests"), .testTarget(name: "T", dependencies: ["HavenLogicTests"])])
S
cd "$P" && swift test 2>&1 | tail -40
