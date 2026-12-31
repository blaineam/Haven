set -e
swift --version
R=$PWD; A=$R/apple
for f in HavenApp/PostCardMedia.swift HavenApp/OutgoingMedia.swift HavenApp/MediaVariants.swift HavenMacUnitTests/VideoFillTests.swift HavenLogicTests/MediaVariantsTests.swift; do swiftc -frontend -parse $A/$f && echo "parsed $f"; done
T=$(mktemp -d); python3 - "$A/HavenApp/PostCardMedia.swift" > $T/b.swift <<'P'
import sys
s=open(sys.argv[1]).read(); a=s.index("struct BlurredMediaBackdrop: View {"); print("import Foundation\n"+s[a:s.index("#if os(macOS)",a)])
P
for v in 5 6; do swiftc -swift-version $v -typecheck $T/b.swift tmpfill/shim.swift $A/HavenApp/MediaVariants.swift && echo "types fit, Swift $v"; done
mkdir -p $T/p/Sources/HavenLogicTests $T/p/Tests/L; cp $A/HavenApp/MediaVariants.swift $T/p/Sources/HavenLogicTests/; cp $A/HavenLogicTests/MediaVariantsTests.swift $T/p/Tests/L/
cat > $T/p/Package.swift <<'P'
// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "L", targets: [.target(name: "HavenLogicTests"), .testTarget(name: "L", dependencies: ["HavenLogicTests"])])
P
cd $T/p; swift test 2>&1 | grep -vE "^\[|passed|started" | tail -30
