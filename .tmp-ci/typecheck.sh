#!/usr/bin/env bash
# What this change adds to the Apple app, against stand-ins for Apple's frameworks.
set -euo pipefail
A=apple/HavenApp; D=$(mktemp -d)
python3 - "$D" <<'P'
import re,sys
D=sys.argv[1]; A='apple/HavenApp/'
strip=lambda s: re.sub(r'^import (?!Foundation).*$','',s,flags=re.M).replace('NSMutableData()','StubData()').replace('out as Data','out.d')
open(D+'/AnimatedMedia.swift','w').write(strip(open(A+'AnimatedMedia.swift').read()))
open(D+'/EmojiGrammar.swift','w').write(strip(open(A+'EmojiGrammar.swift').read()))
m=open(A+'Media.swift').read()
i=m.index('    struct PreparedImage: @unchecked Sendable'); j=m.index('    /// JPEG via ImageIO (no UIKit/AppKit drawing)')
open(D+'/MediaPart.swift','w').write('import Foundation\n@MainActor final class MediaStore {\n'+strip(m[i:j])+'}\n')
g=open(A+'MyGifs.swift').read()
i=g.index('enum AnimatedAttachment {'); j=g.index('// MARK: - Pasteboard')
open(D+'/GifPart.swift','w').write('import Foundation\n'+g[i:j].replace('String(localized: ','String('))
r=open(A+'MediaReoptimize.swift').read()
i=r.index('                // One that moves goes on moving'); j=r.index('                guard let img = MediaStore.shared.item(candidate.ref)')
open(D+'/ReoptPart.swift','w').write('import Foundation\n@MainActor func encodePart(src: URL) async -> String? {\n'+r[i:j]+'return nil\n}\n')
t=open(A+'MediaOptimizationTarget.swift').read()
i=t.index('    private static func probeImage('); j=t.index('    // MARK: Video\n')
open(D+'/TargetPart.swift','w').write('import Foundation\nextension MediaOptimizationTarget {\n'+strip(t[i:j])+'}\n')
r=open(A+'RecoverPhotos.swift').read()
i=r.index('    struct Measured: Sendable'); j=r.index('        let asset = AVURLAsset(url: url)',i)
open(D+'/MeasurePart.swift','w').write('import Foundation\nenum MeasurePart {\n'+strip(r[i:j])+'return nil }\n}\n')
import shutil; shutil.copy(A+'RecoverMatch.swift',D+'/RecoverMatch.swift'); shutil.copy(A+'VideoEncoderTargets.swift',D+'/VideoEncoderTargets.swift')
P
swiftc -typecheck -swift-version 5 .tmp-ci/Stubs.swift "$D"/*.swift
for f in $(git diff --name-only origin/testflight-750 HEAD -- 'apple/*.swift' 2>/dev/null || true); do swiftc -frontend -parse "$f"; done
swiftc -frontend -parse apple/HavenMacUnitTests/*.swift apple/HavenApp/*.swift
echo "parsed and type-checked"
