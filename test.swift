// qq_ax_dump.swift
import Foundation
import AppKit                 // NSRunningApplication
import ApplicationServices    // AX API
import CoreGraphics

let bundleID = "com.tencent.QQMusicMac"

// --- AX utils ---
func axTrusted() -> Bool {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    return AXIsProcessTrustedWithOptions(opts)
}

@discardableResult
func axCopy<T>(_ element: AXUIElement, _ attr: CFString) -> T? {
    var out: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attr, &out)
    if err == .success, let val = out {
        return (val as! T)
    }
    return nil
}

func role(_ e: AXUIElement) -> String {
    (axCopy(e, kAXRoleAttribute as CFString) as CFTypeRef?) as? String ?? ""
}

func children(of e: AXUIElement) -> [AXUIElement] {
    axCopy(e, kAXChildrenAttribute as CFString) ?? []
}

func firstTable(in root: AXUIElement) -> AXUIElement? {
    var stack: [AXUIElement] = [root]
    while let cur = stack.popLast() {
        let r = role(cur)
        if r == (kAXTableRole as String) || r == (kAXListRole as String) {
            return cur
        }
        stack.append(contentsOf: children(of: cur))
    }
    return nil
}

// --- Frame via Position + Size (works on all SDKs) ---
func axPoint(_ e: AXUIElement, _ attr: CFString) -> CGPoint? {
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, attr, &ref) == .success,
          let any = ref,
          CFGetTypeID(any) == AXValueGetTypeID(),
          AXValueGetType(any as! AXValue) == .cgPoint
    else { return nil }
    var p = CGPoint.zero
    AXValueGetValue(any as! AXValue, .cgPoint, &p)
    return p
}


func axSize(_ e: AXUIElement, _ attr: CFString) -> CGSize? {
    var ref: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, attr, &ref) == .success,
          let any = ref,
          CFGetTypeID(any) == AXValueGetTypeID(),
          AXValueGetType(any as! AXValue) == .cgSize
    else { return nil }
    var s = CGSize.zero
    AXValueGetValue(any as! AXValue, .cgSize, &s)
    return s
}


func axFrame(_ e: AXUIElement) -> CGRect? {
    guard let p: CGPoint = axPoint(e, kAXPositionAttribute as CFString),
          let s: CGSize  = axSize(e,  kAXSizeAttribute as CFString) else { return nil }
    return CGRect(origin: p, size: s)
}

// --- Row parsing helpers ---
func rowAllTextsWithFrames(_ row: AXUIElement) -> [(String, CGRect)] {
    var out: [(String, CGRect)] = []
    var stack: [AXUIElement] = [row]
    while let cur = stack.popLast() {
        let r = role(cur)
        if r == (kAXStaticTextRole as String) || r == (kAXTextFieldRole as String) {
            if let v: String = axCopy(cur, kAXValueAttribute as CFString),
               let f = axFrame(cur) {
                let t = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty, t != "HO", !t.hasPrefix("VIP") {
                    out.append((t, f))
                }
            }
        }
        stack.append(contentsOf: children(of: cur))
    }
    return out
}

func looksLikeDuration(_ s: String) -> Bool {
    let parts = s.split(separator: ":")
    if parts.count != 2 { return false }
    if let m = Int(parts[0]), let sec = Int(parts[1]),
       (0...59).contains(m), (0...59).contains(sec) { return true }
    return false
}

// Choose fields by geometry:
// - len  = rightmost duration-looking text
// - alb  = rightmost non-duration text
// - song = leftmost/topmost among remaining
// - author = second left/top among remaining
func parseRowSmart(_ row: AXUIElement) -> [String:String] {
    let pairs = rowAllTextsWithFrames(row)
    guard !pairs.isEmpty else { return ["len":"","song":"","author":"","alb":""] }

    let len = pairs.filter { looksLikeDuration($0.0) }
                   .max { a, b in a.1.midX < b.1.midX }?.0 ?? ""

    let alb = pairs.filter { !looksLikeDuration($0.0) }
                   .max { a, b in a.1.midX < b.1.midX }?.0 ?? ""

    let excluded = Set([len, alb])
    let leftPool = pairs.filter { !excluded.contains($0.0) }
                        .sorted {
                            if abs($0.1.minX - $1.1.minX) > 2 { return $0.1.minX < $1.1.minX }
                            return $0.1.minY < $1.1.minY
                        }

    var song = ""
    var author = ""
    if let leftMost = leftPool.first?.1.minX {
        let nearLeft = leftPool.filter { $0.1.minX <= leftMost + 80 }
                               .sorted { $0.1.minY < $1.1.minY }
        song = nearLeft.first?.0 ?? leftPool.first?.0 ?? ""
        author = nearLeft.dropFirst().first?.0 ?? leftPool.dropFirst().first?.0 ?? ""
    } else {
        song = leftPool.first?.0 ?? ""
        author = leftPool.dropFirst().first?.0 ?? ""
    }

    return ["len": len, "song": song, "author": author, "alb": alb]
}

// --- Scrolling ---
func scrollDown(_ table: AXUIElement) {
    // Try parent scroll area increment; fallback to table increment
    var parent = table
    for _ in 0..<8 {
        var pOut: CFTypeRef?
        if AXUIElementCopyAttributeValue(parent, kAXParentAttribute as CFString, &pOut) == .success,
           let p = pOut {
            parent = (p as! AXUIElement)
            if role(parent) == (kAXScrollAreaRole as String) {
                AXUIElementPerformAction(parent, kAXIncrementAction as CFString)
                usleep(60_000)
                return
            }
        } else { break }
    }
    AXUIElementPerformAction(table, kAXIncrementAction as CFString)
    usleep(60_000)
}

// --- Main ---
guard axTrusted() else {
    fputs("Please enable Accessibility for Terminal and this binary.\n", stderr)
    exit(1)
}
guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
    fputs("QQ Music not running.\n", stderr); exit(1)
}

let appAX = AXUIElementCreateApplication(app.processIdentifier)
let focused: AXUIElement? = axCopy(appAX, kAXFocusedWindowAttribute as CFString)
var window = focused
if window == nil {
    if let windows: [AXUIElement] = axCopy(appAX, kAXWindowsAttribute as CFString),
       let w0 = windows.first { window = w0 }
}
guard let win = window else { fputs("No window.\n", stderr); exit(1) }

guard let table = firstTable(in: win) else {
    fputs("No table/list found. Click inside the Songs list and try again.\n", stderr); exit(1)
}

// Iterate/scroll with end detection
var unique = Set<String>()              // dedupe by a signature
var rowsCollected: [[String:String]] = []
var stagnantPasses = 0

for _ in 0..<300 { // generous upper bound
    let before = unique.count

    if let rows: [AXUIElement] = axCopy(table, kAXRowsAttribute as CFString) {
        for r in rows {
            let rec = parseRowSmart(r)
            let sig = "\(rec["len"] ?? "")|\(rec["song"] ?? "")|\(rec["author"] ?? "")|\(rec["alb"] ?? "")"
            if !sig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !unique.contains(sig) {
                unique.insert(sig)
                rowsCollected.append(rec)
                print("\(rec["len"] ?? "") | \(rec["song"] ?? "") | \(rec["author"] ?? "") | \(rec["alb"] ?? "")")
            }
        }
    }

    if unique.count == before { stagnantPasses += 1 } else { stagnantPasses = 0 }
    if stagnantPasses >= 5 { break }     // no new rows after several passes → end
    scrollDown(table)
}

// Write CSV (len, song, author, alb)
let csvURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    .appendingPathComponent("qqmusic_songs.csv")
var csv = "len,song,author,alb\n"
for r in rowsCollected {
    func q(_ s: String) -> String { "\"\(s.replacingOccurrences(of: "\"", with: "\"\""))\"" }
    csv += "\(q(r["len"] ?? "")),\(q(r["song"] ?? "")),\(q(r["author"] ?? "")),\(q(r["alb"] ?? ""))\n"
}
try? csv.write(to: csvURL, atomically: true, encoding: .utf8)
fputs("Wrote \(rowsCollected.count) rows to \(csvURL.path)\n", stderr)
