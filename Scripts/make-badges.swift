// Draws the README's badges that change with a release. Run by make-release.sh.
//
//   swift Scripts/make-badges.swift <version> <download size>      e.g.  1.0.0 "2.1 MB"
import AppKit

let fonts = "-apple-system, BlinkMacSystemFont, 'SF Pro Text', 'Segoe UI', 'Helvetica Neue', Helvetica, Arial, sans-serif"

func width(_ text: String, _ weight: NSFont.Weight) -> Int {
    Int(ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13, weight: weight)]).width))
}

for (file, label, value, color) in [
    ("release", "Release", CommandLine.arguments[1], "#D9899B"), ("size", "Download", CommandLine.arguments[2], "#8CC6DC"),
] {
    let left = width(label, .medium), right = width(value, .semibold), middle = left + 22, total = middle + right + 22
    let svg = """
    <svg xmlns="http://www.w3.org/2000/svg" width="\(total)" height="28" viewBox="0 0 \(total) 28">
      <title>\(label): \(value)</title>
      <clipPath id="r"><rect width="\(total)" height="28" rx="4"/></clipPath>
      <g clip-path="url(#r)">
        <rect width="\(middle)" height="28" fill="#1C1C1E"/>
        <rect x="\(middle)" width="\(right + 22)" height="28" fill="\(color)"/>
      </g>
      <g font-family="\(fonts)" font-size="13">
        <text x="11" y="18.5" font-weight="500" fill="#fff" fill-opacity="0.82" textLength="\(left)" lengthAdjust="spacingAndGlyphs">\(label)</text>
        <text x="\(middle + 11)" y="18.5" font-weight="600" fill="#141416" textLength="\(right)" lengthAdjust="spacingAndGlyphs">\(value)</text>
      </g>
    </svg>

    """
    try! svg.write(toFile: "docs/images/badge-\(file).svg", atomically: true, encoding: .utf8)
}
