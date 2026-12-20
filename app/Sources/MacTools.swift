import AppKit
import Foundation
import ScreenCaptureKit
import UniformTypeIdentifiers
import ImageIO

enum MacToolError: LocalizedError {
    case unsafePath(String)
    case notFound(String)
    case invalidArgs(String)
    case screenPermission
    case failed(String)

    var errorDescription:String? {
        switch self {
        case .unsafePath(let p): return "Blocked path outside safe user folders: \(p)"
        case .notFound(let p): return "Not found: \(p)"
        case .invalidArgs(let m): return m
        case .screenPermission: return "Allow Screen Recording for Blueski to capture screenshots."
        case .failed(let m): return m
        }
    }
}

struct MacToolResult: Sendable {
    let summary:String
    let path:String?
    let image:CGImage?
    let sourceBounds:CGRect?
    init(summary:String, path:String? = nil, image:CGImage? = nil, sourceBounds:CGRect? = nil) {
        self.summary = summary; self.path = path; self.image = image; self.sourceBounds = sourceBounds
    }
}

/// Safe, fast native macOS file, folder, screenshot, and clipboard engine (OpenSky-class system tools).
/// Strictly sandboxed inside the user's home directory, blocking system/credential directories and destructive deletes.
enum MacTools {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var _lastScreenshotURL:URL?

    static var lastScreenshotURL:URL? {
        get {lock.withLock {_lastScreenshotURL}}
        set {lock.withLock {_lastScreenshotURL = newValue}}
    }

    private static let blockedRelPrefixes:[String] = [
        ".ssh",".aws",".gnupg",".codex",".claude",".claude.json",".gemini",".kube",".docker",".config",".npmrc",".netrc",".git-credentials",
        ".zshrc",".zprofile",".zshenv",".bashrc",".bash_profile",".profile",
        "Library"
    ]

    private static let blockedOpenExtensions:Set<String> = [
        "app","command","terminal","sh","zsh","bash","csh","fish","scpt","applescript","osa","workflow","action",
        "pkg","mpkg","dmg","iso","inetloc","webloc","plist","py","rb","pl","js","mjs","cjs","jar","tool",
        "dylib","so","bundle","prefpane","qlgenerator","saver","exec"
    ]

    private static func pathExistsIncludingSymlink(_ path:String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    private static func isBlockedRelativePath(_ rel:String) -> Bool {
        guard !rel.isEmpty else {return false}
        let parts = rel.split(separator:"/")
        for part in parts {
            if part.hasPrefix(".") {return true}
        }
        let relLow = rel.lowercased()
        for blocked in blockedRelPrefixes {
            let b = blocked.lowercased()
            if relLow == b || relLow.hasPrefix(b + "/") {
                return true
            }
        }
        return false
    }

    /// Resolve natural folder aliases ("Desktop", "Downloads/Demo", "~/Pictures", "my Projects folder")
    /// to a canonical URL strictly inside the user's home directory, blocking symlinks, dotfiles, and Library.
    static func resolveSafePath(_ raw:String, baseHome:String = NSHomeDirectory(), allowHomeRoot:Bool = true, unleashed:Bool = SafetyGuard.isUnleashed()) throws -> URL {
        var cleaned = raw.trimmingCharacters(in:.whitespacesAndNewlines)
            .trimmingCharacters(in:CharacterSet(charactersIn:"\"'“”"))
        guard !cleaned.isEmpty else {throw MacToolError.invalidArgs("Empty path.")}

        // Strip natural phrasing wrappers like "my Downloads folder" or "the Desktop directory".
        let lowClean = cleaned.lowercased()
        for prefix in ["the ","my "] where lowClean.hasPrefix(prefix) {
            cleaned = String(cleaned.dropFirst(prefix.count))
        }
        for suffix in [" folder"," directory"] where cleaned.lowercased().hasSuffix(suffix) {
            cleaned = String(cleaned.dropLast(suffix.count)).trimmingCharacters(in:.whitespaces)
        }

        let rawHomeURL = URL(fileURLWithPath:baseHome, isDirectory:true).standardizedFileURL
        let resolvedHomeURL = rawHomeURL.resolvingSymlinksInPath().standardizedFileURL
        let expanded:URL
        if cleaned == "~" || cleaned.lowercased() == "home" {
            expanded = resolvedHomeURL
        } else if cleaned.hasPrefix("~/") {
            expanded = resolvedHomeURL.appendingPathComponent(String(cleaned.dropFirst(2)))
        } else if cleaned.hasPrefix("/") {
            let rawPrefix = rawHomeURL.path.hasSuffix("/") ? rawHomeURL.path : rawHomeURL.path + "/"
            if cleaned == rawHomeURL.path {
                expanded = resolvedHomeURL
            } else if cleaned.hasPrefix(rawPrefix) {
                expanded = resolvedHomeURL.appendingPathComponent(String(cleaned.dropFirst(rawPrefix.count)))
            } else {
                expanded = URL(fileURLWithPath:cleaned)
            }
        } else {
            let parts = cleaned.split(separator:"/", maxSplits:1, omittingEmptySubsequences:true)
            let head = parts.first.map {String($0).lowercased()} ?? ""
            let tail = parts.count > 1 ? String(parts[1]) : nil
            let aliasMap:[String:String] = [
                "desktop":"Desktop",
                "downloads":"Downloads",
                "download":"Downloads",
                "documents":"Documents",
                "document":"Documents",
                "docs":"Documents",
                "pictures":"Pictures",
                "photos":"Pictures",
                "screenshots":"Desktop",
                "movies":"Movies",
                "videos":"Movies",
                "music":"Music"
            ]
            if let mapped = aliasMap[head] {
                let base = resolvedHomeURL.appendingPathComponent(mapped)
                expanded = tail.map {base.appendingPathComponent($0)} ?? base
            } else {
                // Check Desktop first if an existing folder matches, otherwise default relative to home.
                let onDesktop = resolvedHomeURL.appendingPathComponent("Desktop").appendingPathComponent(cleaned)
                let inHome = resolvedHomeURL.appendingPathComponent(cleaned)
                if FileManager.default.fileExists(atPath:onDesktop.path) {
                    expanded = onDesktop
                } else {
                    expanded = inHome
                }
            }
        }

        let std = expanded.standardizedFileURL
        if unleashed {
            return std
        }
        let homePath = resolvedHomeURL.path.hasSuffix("/") ? resolvedHomeURL.path : resolvedHomeURL.path + "/"
        let candidatePath = std.path
        guard candidatePath == resolvedHomeURL.path || candidatePath.hasPrefix(homePath) else {
            throw MacToolError.unsafePath(raw)
        }

        let rel = candidatePath == resolvedHomeURL.path ? "" : String(candidatePath.dropFirst(homePath.count))
        if rel.isEmpty && !allowHomeRoot {
            throw MacToolError.unsafePath(raw)
        }
        if isBlockedRelativePath(rel) {
            throw MacToolError.unsafePath(raw)
        }

        // Walk every path component under $HOME using lstat() to block BOTH live symlinks into
        // blocked folders AND dangling symlinks escaping outside $HOME.
        var cur = resolvedHomeURL
        for comp in rel.split(separator:"/") {
            cur = cur.appendingPathComponent(String(comp))
            var st = stat()
            if lstat(cur.path, &st) == 0 {
                if (st.st_mode & S_IFMT) == S_IFLNK {
                    throw MacToolError.unsafePath(raw)
                }
            }
        }

        // Double-check resolved canonical path against home containment and blocked prefixes.
        let canonical = std.resolvingSymlinksInPath().standardizedFileURL.path
        guard canonical == resolvedHomeURL.path || canonical.hasPrefix(homePath) else {
            throw MacToolError.unsafePath(raw)
        }
        let canonicalRel = canonical == resolvedHomeURL.path ? "" : String(canonical.dropFirst(homePath.count))
        if isBlockedRelativePath(canonicalRel) {
            throw MacToolError.unsafePath(raw)
        }
        return std
    }

    static func uniqueURL(for target:URL) -> URL {
        if !pathExistsIncludingSymlink(target.path) {return target}
        let dir = target.deletingLastPathComponent()
        let ext = target.pathExtension
        let stem = target.deletingPathExtension().lastPathComponent
        for n in 2...999 {
            let name = ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !pathExistsIncludingSymlink(candidate.path) {return candidate}
        }
        return dir.appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(6))" + (ext.isEmpty ? "" : ".\(ext)"))
    }

    static func savePNG(_ image:CGImage, to url:URL) throws {
        try FileManager.default.createDirectory(at:url.deletingLastPathComponent(), withIntermediateDirectories:true)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw MacToolError.failed("Could not create PNG at \(url.lastPathComponent).")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw MacToolError.failed("Could not finalize PNG at \(url.lastPathComponent).")
        }
    }

    /// Pick the display matching `targetWindowFrame` (max overlap area), else `cursorPoint`, else index 0.
    static func selectDisplayIndex(
        displayFrames:[CGRect],
        targetWindowFrame:CGRect? = nil,
        cursorPoint:CGPoint? = nil
    ) -> Int? {
        guard !displayFrames.isEmpty else {return nil}
        if let win = targetWindowFrame, !win.isEmpty {
            var bestIdx:Int?
            var bestArea:CGFloat = 0
            for (idx, frame) in displayFrames.enumerated() {
                let inter = frame.intersection(win)
                guard !inter.isNull, !inter.isEmpty else {continue}
                let area = inter.width * inter.height
                if area > bestArea {
                    bestArea = area
                    bestIdx = idx
                }
            }
            if let bestIdx {return bestIdx}
        }
        if let pt = cursorPoint, let idx = displayFrames.firstIndex(where:{$0.contains(pt)}) {
            return idx
        }
        return 0
    }

    /// Resolve integer capture scale (1× or 2×) for a given `CGDirectDisplayID` from screen descriptors.
    static func resolvedScale(forDisplayID displayID:UInt32, screens:[(displayID:UInt32, backingScaleFactor:CGFloat)]) -> Int {
        guard let factor = screens.first(where:{ $0.displayID == displayID })?.backingScaleFactor,
              factor.isFinite, factor > 0 else {
            return 2
        }
        return max(1, min(2, Int(factor.rounded())))
    }

    /// Compute an integral top-left pixel crop rect matching `CGImage.cropping(to:)` for normalized 0..1000 inputs.
    static func cropRect(imageSize:CGSize, normX:Int, normY:Int, normW:Int, normH:Int) -> CGRect {
        let fw = max(1.0, imageSize.width.rounded(.down))
        let fh = max(1.0, imageSize.height.rounded(.down))
        let minDimX = min(16.0, fw)
        let minDimY = min(16.0, fh)
        let cx = max(0.0, min(fw - minDimX, fw * CGFloat(min(1000, max(0, normX))) / 1000.0)).rounded(.down)
        let cy = max(0.0, min(fh - minDimY, fh * CGFloat(min(1000, max(0, normY))) / 1000.0)).rounded(.down)
        let cw = max(minDimX, min(fw - cx, fw * CGFloat(min(1000, max(10, normW))) / 1000.0)).rounded(.up)
        let ch = max(minDimY, min(fh - cy, fh * CGFloat(min(1000, max(10, normH))) / 1000.0)).rounded(.up)
        return CGRect(x:cx, y:cy, width:min(fw - cx, cw), height:min(fh - cy, ch))
    }

    /// Project a pixel-space crop rect inside an image back to global top-left CG desktop points.
    static func globalBounds(ofCropRect crop:CGRect, inImageSize imageSize:CGSize, sourceBounds:CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return sourceBounds }
        let sx = sourceBounds.width / imageSize.width
        let sy = sourceBounds.height / imageSize.height
        return CGRect(
            x: sourceBounds.minX + crop.minX * sx,
            y: sourceBounds.minY + crop.minY * sy,
            width: crop.width * sx,
            height: crop.height * sy
        )
    }

    /// Convert a top-left pixel coordinate inside a captured/cropped image into a global top-left CG desktop point.
    static func globalPoint(fromImagePixel pixel:CGPoint, imageSize:CGSize, sourceBounds:CGRect) -> CGPoint {
        guard imageSize.width > 0, imageSize.height > 0 else { return sourceBounds.origin }
        let nx = max(0.0, min(1.0, pixel.x / imageSize.width))
        let ny = max(0.0, min(1.0, pixel.y / imageSize.height))
        return CGPoint(
            x: sourceBounds.minX + sourceBounds.width * nx,
            y: sourceBounds.minY + sourceBounds.height * ny
        )
    }

    /// Convert a top-left pixel coordinate inside a captured image into a 0..1000 `NormalizedPoint`.
    static func normalizedPoint(fromImagePixel pixel:CGPoint, imageSize:CGSize) -> NormalizedPoint? {
        guard imageSize.width > 0, imageSize.height > 0 else { return nil }
        let nx = Int((max(0.0, min(1.0, pixel.x / imageSize.width)) * 1000.0).rounded())
        let ny = Int((max(0.0, min(1.0, pixel.y / imageSize.height)) * 1000.0).rounded())
        return NormalizedPoint(x:nx, y:ny)
    }

    private static func pickActiveDisplay(in content:SCShareableContent, targetPID:pid_t?) -> (display:SCDisplay, scale:Int)? {
        let frames = content.displays.map(\.frame)
        let winBounds:CGRect? = targetPID.flatMap { WindowReader.firstWindowInfo($0)?.bounds }
        let cursor = CGEvent(source:nil)?.location
        guard let idx = selectDisplayIndex(displayFrames:frames, targetWindowFrame:winBounds, cursorPoint:cursor) else {
            return nil
        }
        let chosen = content.displays[idx]
        let screenInfo = NSScreen.screens.compactMap { s -> (displayID:UInt32, backingScaleFactor:CGFloat)? in
            guard let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value else {
                return nil
            }
            return (id, s.backingScaleFactor)
        }
        return (chosen, resolvedScale(forDisplayID:chosen.displayID, screens:screenInfo))
    }

    /// Capture a crisp full-screen or active-window screenshot, save it to disk, and optionally copy it to the clipboard.
    static func takeScreenshot(
        windowOnly:Bool = false,
        targetPID:pid_t? = nil,
        destination:String? = nil,
        copyToClipboard:Bool = true,
        baseHome:String = NSHomeDirectory()
    ) async throws -> MacToolResult {
        guard CGPreflightScreenCaptureAccess() else {throw MacToolError.screenPermission}
        let captured:CGImage
        let sourceBounds:CGRect?
        if windowOnly, let pid = targetPID {
            sourceBounds = WindowReader.firstWindowInfo(pid)?.bounds
            captured = try await WindowReader.capture(pid, maxEdge:2400)
        } else {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly:true)
            guard let picked = pickActiveDisplay(in:content, targetPID:targetPID) else {
                throw MacToolError.failed("No active display found.")
            }
            sourceBounds = picked.display.frame
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
            let filter = SCContentFilter(display:picked.display, excludingWindows:ownWindows)
            let config = SCStreamConfiguration()
            config.width = picked.display.width * picked.scale
            config.height = picked.display.height * picked.scale
            config.showsCursor = false
            captured = try await SCScreenshotManager.captureImage(contentFilter:filter, configuration:config)
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let defaultFile = "Blueski-Screenshot-\(formatter.string(from:Date())).png"

        let destURL:URL
        if let destination, !destination.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            let resolved = try resolveSafePath(destination, baseHome:baseHome)
            var isDir:ObjCBool = false
            if resolved.pathExtension.lowercased() == "png" || resolved.pathExtension.lowercased() == "jpg" || resolved.pathExtension.lowercased() == "jpeg" {
                destURL = uniqueURL(for:resolved)
            } else if FileManager.default.fileExists(atPath:resolved.path, isDirectory:&isDir), isDir.boolValue {
                destURL = uniqueURL(for:resolved.appendingPathComponent(defaultFile))
            } else {
                try FileManager.default.createDirectory(at:resolved, withIntermediateDirectories:true)
                destURL = uniqueURL(for:resolved.appendingPathComponent(defaultFile))
            }
        } else {
            let desktop = try resolveSafePath("Desktop", baseHome:baseHome)
            destURL = uniqueURL(for:desktop.appendingPathComponent(defaultFile))
        }

        try savePNG(captured, to:destURL)
        lastScreenshotURL = destURL

        if copyToClipboard {
            let nsImage = NSImage(cgImage:captured, size:NSSize(width:captured.width, height:captured.height))
            await MainActor.run {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([nsImage, destURL as NSURL])
            }
        }

        let shortPath = destURL.path.replacingOccurrences(of:baseHome, with:"~")
        return MacToolResult(
            summary:"Saved screenshot to \(shortPath)" + (copyToClipboard ? " and copied to clipboard." : "."),
            path:destURL.path,
            image:captured,
            sourceBounds:sourceBounds
        )
    }

    /// Crop an exact normalized 0..1000 rectangle (x, y, w, h) from the display or active window,
    /// copy PNG to clipboard, and optionally save to disk (matching & extending OpenSky's `copy_region`).
    static func copyRegion(
        normX:Int, normY:Int, normW:Int, normH:Int,
        windowOnly:Bool = false,
        targetPID:pid_t? = nil,
        destination:String? = nil,
        copyToClipboard:Bool = true,
        baseHome:String = NSHomeDirectory()
    ) async throws -> MacToolResult {
        guard CGPreflightScreenCaptureAccess() else {throw MacToolError.screenPermission}
        let full:CGImage
        let fullBounds:CGRect?
        if windowOnly, let pid = targetPID {
            fullBounds = WindowReader.firstWindowInfo(pid)?.bounds
            full = try await WindowReader.capture(pid, maxEdge:2400)
        } else {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly:true)
            guard let picked = pickActiveDisplay(in:content, targetPID:targetPID) else {throw MacToolError.failed("No active display found.")}
            fullBounds = picked.display.frame
            let ownPID = ProcessInfo.processInfo.processIdentifier
            let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
            let filter = SCContentFilter(display:picked.display, excludingWindows:ownWindows)
            let config = SCStreamConfiguration()
            config.width = picked.display.width * picked.scale; config.height = picked.display.height * picked.scale; config.showsCursor = false
            full = try await SCScreenshotManager.captureImage(contentFilter:filter, configuration:config)
        }
        let imageSize = CGSize(width:full.width, height:full.height)
        let rect = cropRect(imageSize:imageSize, normX:normX, normY:normY, normW:normW, normH:normH)
        guard let cropped = full.cropping(to:rect) else {
            throw MacToolError.failed("Could not crop selected region.")
        }
        let croppedBounds = fullBounds.map { globalBounds(ofCropRect:rect, inImageSize:imageSize, sourceBounds:$0) }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let fileName = "Blueski-Crop-\(formatter.string(from:Date())).png"
        let destURL:URL
        if let destination, !destination.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            let resolved = try resolveSafePath(destination, baseHome:baseHome)
            if ["png","jpg","jpeg"].contains(resolved.pathExtension.lowercased()) {
                destURL = uniqueURL(for:resolved)
            } else {
                try FileManager.default.createDirectory(at:resolved, withIntermediateDirectories:true)
                destURL = uniqueURL(for:resolved.appendingPathComponent(fileName))
            }
        } else {
            destURL = uniqueURL(for:try resolveSafePath("Desktop", baseHome:baseHome).appendingPathComponent(fileName))
        }
        try savePNG(cropped, to:destURL)
        lastScreenshotURL = destURL

        if copyToClipboard {
            let nsImage = NSImage(cgImage:cropped, size:NSSize(width:cropped.width, height:cropped.height))
            await MainActor.run {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([nsImage, destURL as NSURL])
            }
        }
        let shortPath = destURL.path.replacingOccurrences(of:baseHome, with:"~")
        return MacToolResult(summary:"Cropped region saved to \(shortPath) and copied to clipboard.", path:destURL.path, image:cropped, sourceBounds:croppedBounds)
    }

    /// Record a 1–15 second hardware-encoded screen clip to ~/Movies (matching OpenSky's `record`).
    static func recordScreen(seconds rawSeconds:Int, destination:String? = nil, baseHome:String = NSHomeDirectory()) async throws -> MacToolResult {
        guard CGPreflightScreenCaptureAccess() else {throw MacToolError.screenPermission}
        let secs = min(15, max(1, rawSeconds))
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        let fileName = "Blueski-Recording-\(formatter.string(from:Date())).mov"
        let outURL:URL
        if let destination, !destination.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            let resolved = try resolveSafePath(destination, baseHome:baseHome)
            if ["mov","mp4"].contains(resolved.pathExtension.lowercased()) {
                outURL = uniqueURL(for:resolved)
            } else {
                try FileManager.default.createDirectory(at:resolved, withIntermediateDirectories:true)
                outURL = uniqueURL(for:resolved.appendingPathComponent(fileName))
            }
        } else {
            let movies = try resolveSafePath("Movies", baseHome:baseHome)
            try FileManager.default.createDirectory(at:movies, withIntermediateDirectories:true)
            outURL = uniqueURL(for:movies.appendingPathComponent(fileName))
        }

        try await withCheckedThrowingContinuation { (cont:CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos:.userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath:"/usr/sbin/screencapture")
                p.arguments = ["-v", "-V", String(secs), "-x", outURL.path]
                let errPipe = Pipe()
                p.standardOutput = FileHandle.nullDevice
                p.standardError = errPipe
                let errLock = NSLock()
                var errData = Data()
                let ioGroup = DispatchGroup()
                ioGroup.enter()
                DispatchQueue.global(qos:.utility).async {
                    let data = errPipe.fileHandleForReading.readDataToEndOfFile()
                    errLock.withLock { errData = data }
                    ioGroup.leave()
                }
                let sem = DispatchSemaphore(value:0)
                p.terminationHandler = { _ in sem.signal() }
                do {
                    try p.run()
                    let deadline = DispatchTime.now() + Double(secs) + 15.0
                    if sem.wait(timeout:deadline) == .timedOut {
                        let pid = p.processIdentifier
                        p.terminate()
                        DispatchQueue.global(qos:.utility).asyncAfter(deadline:.now() + 0.5) {
                            if p.isRunning && pid > 0 { kill(pid, SIGKILL) }
                        }
                        cont.resume(throwing:MacToolError.failed("Screen recording timed out after \(secs + 15)s."))
                        return
                    }
                    _ = ioGroup.wait(timeout:.now() + 1.0)
                    let stderrText = errLock.withLock { String(data:errData, encoding:.utf8) ?? "" }
                        .trimmingCharacters(in:.whitespacesAndNewlines)
                    if p.terminationStatus == 0 && FileManager.default.fileExists(atPath:outURL.path) {
                        cont.resume(returning:())
                    } else {
                        let detail = stderrText.isEmpty ? "status \(p.terminationStatus)" : String(stderrText.prefix(160))
                        cont.resume(throwing:MacToolError.failed("Screen recording failed (\(detail))."))
                    }
                } catch {
                    cont.resume(throwing:error)
                }
            }
        }
        let shortPath = outURL.path.replacingOccurrences(of:baseHome, with:"~")
        return MacToolResult(summary:"Saved \(secs)s screen recording to \(shortPath).", path:outURL.path)
    }

    /// Find the newest file in a folder, optionally matching a kind ("screenshot", "image", "pdf", "video", "text", or extension).
    static func latestFile(in folder:String = "Desktop", kind:String? = nil, baseHome:String = NSHomeDirectory()) throws -> URL {
        let dir = try resolveSafePath(folder, baseHome:baseHome)
        let fm = FileManager.default
        let keys:[URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey, .nameKey]
        guard let items = try? fm.contentsOfDirectory(at:dir, includingPropertiesForKeys:keys, options:[.skipsHiddenFiles]) else {
            throw MacToolError.notFound(folder)
        }
        let filter = (kind ?? "").lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        let imageExts:Set<String> = ["png","jpg","jpeg","webp","heic","tiff","gif"]
        let videoExts:Set<String> = ["mov","mp4","mkv","webm"]
        let textExts:Set<String> = ["txt","md","json","csv","py","swift","js","ts","html","css","log"]

        let matching = items.filter { url in
            guard (try? url.resourceValues(forKeys:[.isRegularFileKey]).isRegularFile) == true else {return false}
            if filter.isEmpty {return true}
            let ext = url.pathExtension.lowercased()
            let name = url.lastPathComponent.lowercased()
            switch filter {
            case "screenshot","screenshots":
                return imageExts.contains(ext) && (name.contains("screenshot") || name.contains("screen shot") || name.contains("blueski-screenshot") || name.contains("capture"))
            case "image","images","photo","photos","pic","picture":
                return imageExts.contains(ext)
            case "video","videos":
                return videoExts.contains(ext)
            case "text","doc","note","code":
                return textExts.contains(ext)
            default:
                return ext == filter.trimmingCharacters(in:CharacterSet(charactersIn:".")) || name.contains(filter)
            }
        }
        let sorted = matching.sorted { a, b in
            let da = (try? a.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        if let newest = sorted.first {return newest}
        if filter == "screenshot" || filter == "screenshots", let cached = lastScreenshotURL, fm.fileExists(atPath:cached.path) {
            return cached
        }
        throw MacToolError.notFound("No matching \(filter.isEmpty ? "file" : filter) in \(folder).")
    }

    static func copyOrMove(
        move:Bool,
        source rawSource:String,
        destination rawDest:String,
        baseHome:String = NSHomeDirectory()
    ) throws -> MacToolResult {
        let fm = FileManager.default
        let srcURL:URL
        let lowSrc = rawSource.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        if ["latest_screenshot","latest screenshot","last screenshot","screenshot","it","that"].contains(lowSrc) {
            if let cached = lastScreenshotURL, fm.fileExists(atPath:cached.path) {
                srcURL = cached
            } else {
                srcURL = try latestFile(in:"Desktop", kind:"screenshot", baseHome:baseHome)
            }
        } else {
            srcURL = try resolveSafePath(rawSource, baseHome:baseHome, allowHomeRoot:false)
        }
        guard fm.fileExists(atPath:srcURL.path) else {
            throw MacToolError.notFound(rawSource)
        }

        let dstResolved = try resolveSafePath(rawDest, baseHome:baseHome, allowHomeRoot:false)
        var dstIsDir:ObjCBool = false
        let finalDest:URL
        if fm.fileExists(atPath:dstResolved.path, isDirectory:&dstIsDir) {
            if dstIsDir.boolValue {
                finalDest = uniqueURL(for:dstResolved.appendingPathComponent(srcURL.lastPathComponent))
            } else {
                finalDest = uniqueURL(for:dstResolved)
            }
        } else if dstResolved.pathExtension.isEmpty && !srcURL.pathExtension.isEmpty {
            // Treat extensionless destination as a folder to create!
            try fm.createDirectory(at:dstResolved, withIntermediateDirectories:true)
            finalDest = uniqueURL(for:dstResolved.appendingPathComponent(srcURL.lastPathComponent))
        } else {
            try fm.createDirectory(at:dstResolved.deletingLastPathComponent(), withIntermediateDirectories:true)
            finalDest = uniqueURL(for:dstResolved)
        }

        if move {
            try fm.moveItem(at:srcURL, to:finalDest)
            if lastScreenshotURL == srcURL {lastScreenshotURL = finalDest}
        } else {
            try fm.copyItem(at:srcURL, to:finalDest)
        }
        let shortDst = finalDest.path.replacingOccurrences(of:baseHome, with:"~")
        return MacToolResult(summary:"\(move ? "Moved" : "Copied") \(srcURL.lastPathComponent) to \(shortDst).", path:finalDest.path)
    }

    static func makeDirectory(_ rawPath:String, baseHome:String = NSHomeDirectory()) throws -> MacToolResult {
        let dir = try resolveSafePath(rawPath, baseHome:baseHome, allowHomeRoot:false)
        try FileManager.default.createDirectory(at:dir, withIntermediateDirectories:true)
        let shortPath = dir.path.replacingOccurrences(of:baseHome, with:"~")
        return MacToolResult(summary:"Created folder \(shortPath).", path:dir.path)
    }

    static func listDirectory(_ rawPath:String, limit:Int = 40, baseHome:String = NSHomeDirectory(), unleashed:Bool = SafetyGuard.isUnleashed()) throws -> MacToolResult {
        let dir = try resolveSafePath(rawPath, baseHome:baseHome, unleashed:unleashed)
        let fm = FileManager.default
        let resolvedHome = URL(fileURLWithPath:baseHome, isDirectory:true).resolvingSymlinksInPath().standardizedFileURL.path
        let homePrefix = resolvedHome.hasSuffix("/") ? resolvedHome : resolvedHome + "/"
        let keys:[URLResourceKey] = [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey, .isSymbolicLinkKey]
        let listOpts:FileManager.DirectoryEnumerationOptions = unleashed ? [] : [.skipsHiddenFiles]
        guard let rawItems = try? fm.contentsOfDirectory(at:dir, includingPropertiesForKeys:keys, options:listOpts) else {
            throw MacToolError.notFound(rawPath)
        }
        let items = unleashed ? rawItems : rawItems.filter { url in
            let p = url.standardizedFileURL.path
            let rel = p.hasPrefix(homePrefix) ? String(p.dropFirst(homePrefix.count)) : url.lastPathComponent
            if isBlockedRelativePath(rel) {return false}
            if (try? url.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) == true {return false}
            return true
        }
        let sorted = items.sorted { a, b in
            let da = (try? a.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        let lines = sorted.prefix(limit).map { url -> String in
            let vals = try? url.resourceValues(forKeys:[.isDirectoryKey, .fileSizeKey])
            if vals?.isDirectory == true {return "[dir] \(url.lastPathComponent)"}
            let sz = vals?.fileSize ?? 0
            return "\(url.lastPathComponent) (\(sz >= 1024 ? "\(sz/1024) KB" : "\(sz) B"))"
        }
        let shortDir = dir.path.replacingOccurrences(of:baseHome, with:"~")
        let body = lines.isEmpty ? "\(shortDir) is empty." : "\(shortDir) (\(items.count) items, newest first):\n" + lines.joined(separator:"\n")
        return MacToolResult(summary:body, path:dir.path)
    }

    static func findFiles(query:String, in rawPath:String = "~", limit:Int = 30, baseHome:String = NSHomeDirectory(), unleashed:Bool = SafetyGuard.isUnleashed()) throws -> MacToolResult {
        let q = query.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        guard !q.isEmpty else {throw MacToolError.invalidArgs("Empty search query.")}
        let fm = FileManager.default
        let resolvedHome = URL(fileURLWithPath:baseHome, isDirectory:true).resolvingSymlinksInPath().standardizedFileURL.path
        let homePrefix = resolvedHome.hasSuffix("/") ? resolvedHome : resolvedHome + "/"
        let roots:[URL]
        if rawPath == "~" || rawPath.isEmpty {
            roots = ["Desktop","Downloads","Documents","Pictures"].compactMap {try? resolveSafePath($0, baseHome:baseHome, unleashed:unleashed)}
        } else {
            roots = [try resolveSafePath(rawPath, baseHome:baseHome, unleashed:unleashed)]
        }
        var matches:[String] = []
        for root in roots {
            let baseDepth = root.pathComponents.count
            let enumOpts:FileManager.DirectoryEnumerationOptions = unleashed ? [.skipsPackageDescendants] : [.skipsHiddenFiles, .skipsPackageDescendants]
            guard let enumerator = fm.enumerator(at:root, includingPropertiesForKeys:[.isDirectoryKey, .isSymbolicLinkKey], options:enumOpts) else {continue}
            while let url = enumerator.nextObject() as? URL {
                let p = url.standardizedFileURL.path
                let rel = p.hasPrefix(homePrefix) ? String(p.dropFirst(homePrefix.count)) : ""
                let isLink = (try? url.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink) == true
                if !unleashed && (isLink || isBlockedRelativePath(rel)) {
                    enumerator.skipDescendants()
                    continue
                }
                let depth = url.pathComponents.count - baseDepth
                if depth > 3 {enumerator.skipDescendants(); continue}
                if url.lastPathComponent.lowercased().contains(q) {
                    matches.append(url.path.replacingOccurrences(of:resolvedHome, with:"~").replacingOccurrences(of:baseHome, with:"~"))
                    if matches.count >= limit {break}
                }
            }
            if matches.count >= limit {break}
        }
        let summary = matches.isEmpty ? "No files matching “\(query)”." : "Matches:\n" + matches.joined(separator:"\n")
        return MacToolResult(summary:summary)
    }

    static func readTextFile(_ rawPath:String, baseHome:String = NSHomeDirectory()) throws -> MacToolResult {
        let url = try resolveSafePath(rawPath, baseHome:baseHome, allowHomeRoot:false)
        guard FileManager.default.fileExists(atPath:url.path) else {throw MacToolError.notFound(rawPath)}
        let data = try Data(contentsOf:url, options:.mappedIfSafe)
        let slice = data.prefix(16_384)
        guard let text = String(data:slice, encoding:.utf8) else {
            throw MacToolError.failed("File is not readable UTF-8 text: \(url.lastPathComponent)")
        }
        let suffix = data.count > 16_384 ? "\n…(truncated)" : ""
        return MacToolResult(summary:SecretRedactor.redact(text) + suffix, path:url.path)
    }

    static func writeTextFile(_ rawPath:String, content:String, append:Bool = false, baseHome:String = NSHomeDirectory()) throws -> MacToolResult {
        let target = try resolveSafePath(rawPath, baseHome:baseHome, allowHomeRoot:false)
        let fm = FileManager.default
        try fm.createDirectory(at:target.deletingLastPathComponent(), withIntermediateDirectories:true)
        let finalURL:URL
        if append && fm.fileExists(atPath:target.path) {
            finalURL = target
            let existing = (try? String(contentsOf:target, encoding:.utf8)) ?? ""
            let joined = existing.isEmpty ? content : (existing.hasSuffix("\n") ? existing + content : existing + "\n" + content)
            try joined.write(to:target, atomically:true, encoding:.utf8)
        } else {
            finalURL = uniqueURL(for:target)
            try content.write(to:finalURL, atomically:true, encoding:.utf8)
        }
        let shortPath = finalURL.path.replacingOccurrences(of:baseHome, with:"~")
        return MacToolResult(summary:"Wrote \(shortPath).", path:finalURL.path)
    }

    @MainActor static func openOrReveal(_ rawPath:String, reveal:Bool = false, baseHome:String = NSHomeDirectory(), unleashed:Bool = SafetyGuard.isUnleashed()) throws -> MacToolResult {
        let url = try resolveSafePath(rawPath, baseHome:baseHome, allowHomeRoot:unleashed, unleashed:unleashed)
        guard FileManager.default.fileExists(atPath:url.path) else {throw MacToolError.notFound(rawPath)}
        if reveal {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return MacToolResult(summary:"Revealed \(url.lastPathComponent) in Finder.", path:url.path)
        }
        if !unleashed {
            let ext = url.pathExtension.lowercased()
            if blockedOpenExtensions.contains(ext) {
                throw MacToolError.unsafePath("Blocked opening executable/script file: \(url.lastPathComponent)")
            }
            var st = stat()
            if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, (st.st_mode & 0o111) != 0 {
                throw MacToolError.unsafePath("Blocked opening executable file: \(url.lastPathComponent)")
            }
        }
        guard NSWorkspace.shared.open(url) else {
            throw MacToolError.failed("Could not open \(url.lastPathComponent).")
        }
        return MacToolResult(summary:"Opened \(url.lastPathComponent).", path:url.path)
    }

    @MainActor static func readClipboard() -> MacToolResult {
        let pb = NSPasteboard.general
        if let text = pb.string(forType:.string), !text.isEmpty {
            return MacToolResult(summary:"Clipboard text:\n\(SecretRedactor.redact(String(text.prefix(4000))))")
        }
        if let urls = pb.readObjects(forClasses:[NSURL.self]) as? [URL], !urls.isEmpty {
            return MacToolResult(summary:"Clipboard files:\n" + urls.map{$0.path}.joined(separator:"\n"))
        }
        return MacToolResult(summary:"Clipboard is empty or contains non-text data.")
    }

    @MainActor static func writeClipboard(_ text:String) -> MacToolResult {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType:.string)
        return MacToolResult(summary:"Copied text to clipboard.")
    }

    /// Unified dispatcher for Codex `files` dynamic tool calls.
    static func runToolCall(args:[String:Any], targetPID:pid_t?, mode:ExecutionMode) async throws -> MacToolResult {
        let op = (args["op"] as? String ?? "").lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
        guard mode.allowsFileOperation(op) else {
            throw MacToolError.invalidArgs("Preview only in \(mode.rawValue). No changes made.")
        }
        let path = args["path"] as? String ?? ""
        let dest = args["destination"] as? String ?? ""
        let query = args["query"] as? String ?? ""
        let content = args["content"] as? String ?? ""
        switch op {
        case "screenshot":
            let windowOnly = (args["target"] as? String ?? "screen").lowercased() == "window"
            let copyClip = (args["copy_to_clipboard"] as? Bool) ?? true
            return try await takeScreenshot(windowOnly:windowOnly, targetPID:targetPID, destination:dest.isEmpty ? (path.isEmpty ? nil : path) : dest, copyToClipboard:copyClip)
        case "copy_region":
            let rx = (args["x"] as? Int) ?? Int(args["x"] as? Double ?? 0)
            let ry = (args["y"] as? Int) ?? Int(args["y"] as? Double ?? 0)
            let rw = (args["w"] as? Int) ?? Int(args["w"] as? Double ?? 1000)
            let rh = (args["h"] as? Int) ?? Int(args["h"] as? Double ?? 1000)
            let windowOnly = (args["target"] as? String ?? "screen").lowercased() == "window"
            let copyClip = (args["copy_to_clipboard"] as? Bool) ?? true
            return try await copyRegion(normX:rx, normY:ry, normW:rw, normH:rh, windowOnly:windowOnly, targetPID:targetPID, destination:dest.isEmpty ? nil : dest, copyToClipboard:copyClip)
        case "record":
            let secs = (args["seconds"] as? Int) ?? Int(args["seconds"] as? Double ?? 5)
            return try await recordScreen(seconds:secs, destination:dest.isEmpty ? (path.isEmpty ? nil : path) : dest)
        case "list":
            return try listDirectory(path.isEmpty ? "Desktop" : path)
        case "latest":
            let url = try latestFile(in:path.isEmpty ? "Desktop" : path, kind:query.isEmpty ? nil : query)
            return MacToolResult(summary:"Latest file: \(url.path.replacingOccurrences(of:NSHomeDirectory(), with:"~"))", path:url.path)
        case "find":
            return try findFiles(query:query.isEmpty ? path : query, in:path.isEmpty || query.isEmpty ? "~" : path)
        case "copy":
            return try copyOrMove(move:false, source:path, destination:dest)
        case "move":
            return try copyOrMove(move:true, source:path, destination:dest)
        case "mkdir":
            return try makeDirectory(path.isEmpty ? dest : path)
        case "read_text":
            return try readTextFile(path)
        case "write_text":
            let append = (args["append"] as? Bool) ?? false
            return try writeTextFile(path, content:content, append:append)
        case "reveal":
            return try await MainActor.run {try openOrReveal(path, reveal:true)}
        case "open_file":
            return try await MainActor.run {try openOrReveal(path, reveal:false)}
        case "clipboard_read":
            return await MainActor.run {readClipboard()}
        case "clipboard_write":
            return await MainActor.run {writeClipboard(content.isEmpty ? path : content)}
        default:
            throw MacToolError.invalidArgs("Unsupported files op: \(op)")
        }
    }
}
