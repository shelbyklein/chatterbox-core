import AppKit
import CryptoKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// A logo for each project folder, shown on its Home tile and in the sidebar.
///
/// One you chose ("Set Project Icon…") is copied into Chatterbox's data, so moving or
/// deleting the original doesn't lose it. Otherwise the folder's own logo is used when it has
/// one: an app icon in an asset catalog, a logo or icon file, or a favicon. Looked up once per
/// folder, off the main thread, and kept as a small thumbnail.
@MainActor
@Observable
final class ProjectIcons {
    static let shared = ProjectIcons()

    /// Subscript-compatible view over the cost-bounded NSCache (does not subscribe SwiftUI to
    /// whole-dictionary mutations when unrelated project icons finish loading).
    struct IconCacheView {
        fileprivate let cache: NSCache<NSString, NSImage>
        subscript(_ folder: String) -> NSImage? {
            cache.object(forKey: folder as NSString)
        }
    }

    /// Incremented only when the user explicitly sets or removes a custom project icon.
    private(set) var editRevision = 0
    @ObservationIgnored private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 128
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()
    @ObservationIgnored private var looked: Set<String> = []
    @ObservationIgnored private var inFlight: [String: Task<NSImage?, Never>] = [:]
    @ObservationIgnored private var customExistsCache: [String: Bool] = [:]

    var icons: IconCacheView { IconCacheView(cache: cache) }

    /// Where chosen icons are kept, beside the conversations (tests keep theirs apart).
    private static var directory: URL { ProjectIconLookup.directory }

    nonisolated private static func customFile(for folder: String, in directory: URL) -> URL {
        ProjectIconLookup.customFile(for: folder, in: directory)
    }

    private func store(_ image: NSImage, for folder: String) {
        let cost = max(1, Int(image.size.width * image.size.height * 4))
        cache.setObject(image, forKey: folder as NSString, cost: cost)
    }

    /// Finds the folder's icon the first time it's asked for (fire-and-forget wrapper).
    func load(_ folder: String?) {
        guard let folder else { return }
        Task { _ = await loadIcon(folder) }
    }

    /// Returns a cached project icon immediately or loads & caches it off-main.
    func loadIcon(_ folder: String?) async -> NSImage? {
        guard let folder else { return nil }
        if let existing = cache.object(forKey: folder as NSString) { return existing }
        if let task = inFlight[folder] { return await task.value }
        if looked.contains(folder) { return nil }
        looked.insert(folder)
        let directory = Self.directory
        let task = Task<NSImage?, Never> {
            let result = await Task.detached(priority: .utility) { () -> (Bool, NSImage?) in
                let custom = Self.customFile(for: folder, in: directory)
                let hasCustomFile = FileManager.default.fileExists(atPath: custom.path)
                let source = hasCustomFile ? custom : Self.detect(in: folder)
                let image = source.flatMap { Self.thumbnail($0, side: 128) }
                return (hasCustomFile, image)
            }.value
            self.customExistsCache[folder] = result.0
            if let image = result.1 { self.store(image, for: folder) }
            self.inFlight[folder] = nil
            return result.1
        }
        inFlight[folder] = task
        return await task.value
    }

    /// Asks for an image and keeps a copy of it as the project's icon.
    func choose(for folder: String) {
        let panel = NSOpenPanel()
        panel.message = "Choose an image to use as this project's icon"
        panel.allowedContentTypes = [.image]
        panel.directoryURL = URL(fileURLWithPath: folder)
        guard panel.runModal() == .OK, let url = panel.url,
              let image = Self.thumbnail(url, side: 256),
              let png = NSBitmapImageRep(data: image.tiffRepresentation ?? Data())?.representation(using: .png, properties: [:])
        else { return }
        let directory = Self.directory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? png.write(to: Self.customFile(for: folder, in: directory), options: .atomic)
        customExistsCache[folder] = true
        looked.insert(folder)
        inFlight[folder]?.cancel()
        inFlight[folder] = nil
        let saved = Self.thumbnail(Self.customFile(for: folder, in: directory), side: 128) ?? image
        store(saved, for: folder)
        editRevision += 1
    }

    /// Back to the folder's own logo, or none.
    func remove(for folder: String) {
        try? FileManager.default.removeItem(at: Self.customFile(for: folder, in: Self.directory))
        customExistsCache[folder] = false
        cache.removeObject(forKey: folder as NSString)
        looked.remove(folder)
        inFlight[folder]?.cancel()
        inFlight[folder] = nil
        editRevision += 1
        load(folder)
    }

    func hasCustom(_ folder: String) -> Bool {
        if let cached = customExistsCache[folder] { return cached }
        let exists = FileManager.default.fileExists(atPath: Self.customFile(for: folder, in: Self.directory).path)
        customExistsCache[folder] = exists
        return exists
    }

    /// The best logo in the folder, searched a few levels deep.
    nonisolated static func detect(in folder: String) -> URL? {
        ProjectIconLookup.detect(in: folder, allowSVG: true)
    }

    nonisolated private static func thumbnail(_ url: URL, side: Int) -> NSImage? {
        if url.pathExtension.lowercased() == "svg" {
            // ImageIO doesn't read SVG; AppKit does.
            guard let image = NSImage(contentsOf: url), image.isValid else { return nil }
            let size = NSSize(width: side, height: side)
            return NSImage(size: size, flipped: false) { rect in image.draw(in: rect); return true }
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
              ] as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// Custom SF Symbol overrides for Hub Spaces (both Project Spaces and Studio Spaces, across
/// vertical Hubs and By Playbook views). Custom pictures reuse `ProjectIcons.shared` keyed by folder.
@MainActor
@Observable
final class SpaceIcons {
    static let shared = SpaceIcons()

    private(set) var symbols: [String: String] = [:]
    private(set) var names: [String: String] = [:]

    private static var fileURL: URL {
        RuntimePaths.data.appendingPathComponent("SpaceIcons.json")
    }

    private static var namesFileURL: URL {
        RuntimePaths.data.appendingPathComponent("SpaceNames.json")
    }

    private init() {
        reload()
    }

    func reload() {
        if let data = try? Data(contentsOf: Self.fileURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            symbols = decoded
        } else {
            symbols = [:]
        }
        if let data = try? Data(contentsOf: Self.namesFileURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            names = decoded
        } else {
            names = [:]
        }
    }

    func symbol(forKey key: String) -> String? {
        symbols[key]
    }

    func setSymbol(_ symbol: String?, forKey key: String) {
        let cleaned = symbol?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleaned, !cleaned.isEmpty {
            symbols[key] = cleaned
        } else {
            symbols.removeValue(forKey: key)
        }
        save(symbols, to: Self.fileURL)
    }

    func name(forKey key: String) -> String? {
        names[key]
    }

    func setName(_ name: String?, forKey key: String) {
        let cleaned = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleaned, !cleaned.isEmpty {
            names[key] = cleaned
        } else {
            names.removeValue(forKey: key)
        }
        save(names, to: Self.namesFileURL)
    }

    func hasCustomSymbol(forKey key: String) -> Bool {
        symbols[key] != nil
    }

    private func save(_ dict: [String: String], to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(dict) {
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Stable persistence key for a Space: Studio UUID (uppercased) or normalized project folder path.
    static func key(studioID: UUID?, projectFolder: String?) -> String {
        if let studioID { return "studio:" + studioID.uuidString.uppercased() }
        if let projectFolder, !projectFolder.isEmpty { return "project:" + RuntimePaths.normalize(projectFolder) }
        return ""
    }
}
