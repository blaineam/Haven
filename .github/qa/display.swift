// GitHub's Macs start with a 1024 by 768 screen, and Haven's window is wider: buttons past the edge can't be clicked.
// This picks the largest ordinary size the screen offers.
import CoreGraphics
import Foundation

let screen = CGMainDisplayID()
let all = (CGDisplayCopyAllDisplayModes(screen, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as? [CGDisplayMode]) ?? []
print("now \(CGDisplayPixelsWide(screen))x\(CGDisplayPixelsHigh(screen)); offered:",
      Set(all.map { "\($0.width)x\($0.height)" }).sorted().joined(separator: " "))
guard let best = all.filter({ $0.isUsableForDesktopGUI() && $0.width <= 2560 }).max(by: { $0.width * $0.height < $1.width * $1.height })
else { print("::error::this screen offers no other size"); exit(1) }
var change: CGDisplayConfigRef?
CGBeginDisplayConfiguration(&change)
CGConfigureDisplayWithDisplayMode(change, screen, best, nil)
let result = CGCompleteDisplayConfiguration(change, .permanently)
print("asked for \(best.width)x\(best.height), result \(result.rawValue), now \(CGDisplayPixelsWide(screen))x\(CGDisplayPixelsHigh(screen))")
if CGDisplayPixelsWide(screen) < 1600 { print("::error::the screen is still too small for Haven's window"); exit(1) }
