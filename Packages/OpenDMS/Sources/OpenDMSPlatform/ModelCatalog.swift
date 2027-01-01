import Foundation
import OpenDMSCore

public struct ModelFile: Sendable {
    public let path: String
    public let size: Int64
    public let sha256: String
}

/// A model on Hugging Face, pinned to one revision and to the checksum of every file.
public struct LocalModel: Sendable {
    public let descriptor: ModelDescriptor
    public let repository, revision: String
    public let files: [ModelFile]

    public var totalSize: Int64 { files.reduce(0) { $0 + $1.size } }

    /// Whether all files are in the folder with the expected size.
    ///
    /// This does not read the files, because hashing gigabytes takes seconds. It relies
    /// on `ModelDownloader`, which gives a file its final name only after its checksum
    /// matched. The size also catches a file that was cut short later.
    public func isComplete(in directory: URL) -> Bool {
        files.allSatisfy { $0.isComplete(in: directory) }
    }
}

extension ModelFile {
    func isComplete(in directory: URL) -> Bool {
        directory.appending(path: path).fileSize == size
    }
}

extension URL {
    /// Nil if there is no such file.
    var fileSize: Int64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path(percentEncoded: false))
        return (attributes?[.size] as? NSNumber)?.int64Value
    }
}

/// The models that the app offers. All are under the Apache 2.0 license.
///
/// Only files that are read when the model is loaded are listed. The repositories also
/// contain settings for images and videos, which openDMS does not use.
public enum ModelCatalog {
    public static let all = [qwen2B, qwen4B, qwen9B]

    public static let qwen2B = LocalModel(
        descriptor: ModelDescriptor(id: "qwen3.5-2b", displayName: "Qwen3.5 2B", contextTokens: contextTokens),
        repository: "mlx-community/Qwen3.5-2B-MLX-4bit",
        revision: "93760be4f1f69842a46bc13dbdc0f19e291392a3",
        files: [
            ModelFile(
                path: "config.json", size: 3113,
                sha256: "beb7fc5a6e0405fe332821cf1a8ef7b69bb390a8c8933171647de5579debf949"),
            ModelFile(
                path: "chat_template.jinja", size: 7755,
                sha256: "273d8e0e683b885071fb17e08d71e5f2a5ddfb5309756181681de4f5a1822d80"),
            tokenizerConfig, tokenizer,
            ModelFile(
                path: "model.safetensors.index.json", size: 81722,
                sha256: "8294c05cca7d53a6c33e3db2b379539bd296d054e0b689711b16b6ac93c7e49d"),
            ModelFile(
                path: "model.safetensors", size: 1_722_271_785,
                sha256: "713fe7e5d3c3965f7106b0d0ee17615f7869c23c8d327996df8c1196fbcf07d5"),
        ])

    public static let qwen4B = LocalModel(
        descriptor: ModelDescriptor(id: "qwen3.5-4b", displayName: "Qwen3.5 4B", contextTokens: contextTokens),
        repository: "mlx-community/Qwen3.5-4B-MLX-4bit",
        revision: "32f3e8ecf65426fc3306969496342d504bfa13f3",
        files: [
            ModelFile(
                path: "config.json", size: 3366,
                sha256: "f3efc81b2ea8d96a45301037d3ccccbcccdef44a961845c87f286aaddbc6eaaa"),
            chatTemplate, tokenizerConfig, tokenizer,
            ModelFile(
                path: "model.safetensors.index.json", size: 101_944,
                sha256: "52e534c41f7b97708329c85f762e5882bf48bd5955a422c6ae74eba321e6048a"),
            ModelFile(
                path: "model.safetensors", size: 3_034_300_695,
                sha256: "5fb9acd0246866381cf8c5c354c6db1019f6498eec4ccb4f5edcc71ffeacb2db"),
        ])

    public static let qwen9B = LocalModel(
        descriptor: ModelDescriptor(id: "qwen3.5-9b", displayName: "Qwen3.5 9B", contextTokens: contextTokens),
        repository: "mlx-community/Qwen3.5-9B-MLX-4bit",
        revision: "938d8919941c6e7efd3c7150eff7fe9d12afa631",
        files: [
            ModelFile(
                path: "config.json", size: 3331,
                sha256: "a96942cb6a8a1d3f1d17514d81a1925d04362a6a3233b389d13012211baaa9f8"),
            chatTemplate, tokenizerConfig, tokenizer,
            ModelFile(
                path: "model.safetensors.index.json", size: 123_592,
                sha256: "dd023913fb87cfdae27fb11dcf695117c925833796ccac3c64117d6652d8ff1e"),
            ModelFile(
                path: "model-00001-of-00002.safetensors", size: 5_349_771_222,
                sha256: "a68b87558c6ef43f74c2bd63ce7e9092ceddc3101f3def0030774bae5f42aadd"),
            ModelFile(
                path: "model-00002-of-00002.safetensors", size: 600_449_850,
                sha256: "b0a770bf8469c7f3f18756a0e0283f1c1174344a83e059a4e483f6af4907352d"),
        ])

    /// `max_position_embeddings` in each model's `config.json`.
    private static let contextTokens = 262_144

    // The same in all repositories, except the chat template of 2B.
    private static let tokenizer = ModelFile(
        path: "tokenizer.json", size: 19_989_343,
        sha256: "87a7830d63fcf43bf241c3c5242e96e62dd3fdc29224ca26fed8ea333db72de4")
    private static let tokenizerConfig = ModelFile(
        path: "tokenizer_config.json", size: 1139,
        sha256: "e98f1901ac6f0adff67b1d540bfa0c36ac1a0cf59eb72ed78146ef89aafa1182")
    private static let chatTemplate = ModelFile(
        path: "chat_template.jinja", size: 7756,
        sha256: "a4aee8afcf2e0711942cf848899be66016f8d14a889ff9ede07bca099c28f715")
}
