import Foundation

/// Where PersonaPlex lives on this Mac: the helper Friday runs it in (built by `make personaplex`, embedded in a
/// Release app when it was built) and the model, which is never bundled — the person installs it from Settings.
public struct PersonaPlexInstallation: Sendable {
    /// The 4-bit MLX conversion of nvidia/personaplex-7b-v1 (CC-BY-NC-4.0, like the original weights).
    public static let modelID = "aufklarer/PersonaPlex-7B-MLX-4bit"
    /// What `install` downloads, as Settings shows it before anything is fetched.
    public static let downloadBytes: Int64 = 5_400_000_000
    /// Files the helper loads; the voice is the one Friday uses.
    static let requiredFiles = [
        "config.json", "temporal.safetensors", "depformer.safetensors", "embeddings.safetensors", "mimi.safetensors",
        "tokenizer_spm_32k_3.model", "voices/NATF2.safetensors",
    ]

    /// The helper executable, if one was built or embedded.
    public var helper: URL?
    /// The folder handed to the helper as its cache root (speech-swift reads voices from below it).
    public var cacheRoot: URL

    public init(helper: URL?, cacheRoot: URL) {
        self.helper = helper
        self.cacheRoot = cacheRoot
    }

    public var modelDirectory: URL {
        cacheRoot.appendingPathComponent("qwen3-speech/models/\(Self.modelID)", isDirectory: true)
    }

    /// MLX compiles nothing at run time: its Metal kernels must sit next to the helper.
    public var helperIsComplete: Bool {
        guard let helper, FileManager.default.isExecutableFile(atPath: helper.path) else { return false }
        let folder = helper.deletingLastPathComponent()
        return ["mlx.metallib", "Resources/mlx.metallib"].contains {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }

    public var modelIsInstalled: Bool {
        Self.requiredFiles.allSatisfy { FileManager.default.fileExists(atPath: modelDirectory.appendingPathComponent($0).path) }
    }

    /// Bytes the model takes in its folder (linked files count as what they point to).
    public var modelBytes: Int64 {
        guard let walker = FileManager.default.enumerator(at: modelDirectory, includingPropertiesForKeys: nil) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            let resolved = url.resolvingSymlinksInPath()
            if let size = try? resolved.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), size.isRegularFile == true {
                total += Int64(size.fileSize ?? 0)
            }
        }
        return total
    }

    /// Finds the helper: inside Friday.app (Contents/Resources/PersonaPlex, embedded by a Release build when it was
    /// built), else the repository's build output (Vendor/PersonaPlex/bin, from `make personaplex`) — a development build.
    public static func locate(repositoryRoot: URL?, applicationSupport: URL) -> PersonaPlexInstallation {
        var candidates: [URL] = []
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/PersonaPlex/friday-personaplex")
        candidates.append(bundled)
        if let repositoryRoot {
            candidates.append(repositoryRoot.appendingPathComponent("Vendor/PersonaPlex/bin/friday-personaplex"))
        }
        let helper = candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
        return PersonaPlexInstallation(helper: helper, cacheRoot: applicationSupport.appendingPathComponent("Models/PersonaPlex", isDirectory: true))
    }

    // MARK: Using a copy already on this Mac

    /// A complete download of the model by the Hugging Face tools (`~/.cache/huggingface/hub`), if there is one.
    public static func existingDownload(hubRoot: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".cache/huggingface/hub")) -> URL? {
        let snapshots = hubRoot.appendingPathComponent("models--" + modelID.replacingOccurrences(of: "/", with: "--") + "/snapshots")
        let found = (try? FileManager.default.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil)) ?? []
        return found.first { snapshot in
            requiredFiles.allSatisfy { FileManager.default.fileExists(atPath: snapshot.appendingPathComponent($0).path) }
        }
    }

    /// Uses a copy already downloaded on this Mac instead of downloading it again: each file is linked (no space
    /// used). Folders are made real, because speech-swift does not follow a linked folder when it checks the model.
    public func link(from snapshot: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: modelDirectory)
        try fm.createDirectory(at: modelDirectory, withIntermediateDirectories: true)
        guard let walker = fm.enumerator(at: snapshot, includingPropertiesForKeys: nil) else { return }
        for case let url as URL in walker {
            let relative = String(url.path.dropFirst(snapshot.path.count + 1))
            let target = modelDirectory.appendingPathComponent(relative)
            let resolved = url.resolvingSymlinksInPath()
            var isFolder: ObjCBool = false
            guard fm.fileExists(atPath: resolved.path, isDirectory: &isFolder) else { continue }
            if isFolder.boolValue {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
            } else {
                try fm.createSymbolicLink(at: target, withDestinationURL: resolved)
            }
        }
    }

    /// Removes the model from Friday's folder (a linked copy stays where it was downloaded).
    public func removeModel() throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cacheRoot.path) else { return }
        try fm.removeItem(at: cacheRoot)
    }
}
