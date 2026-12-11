import Foundation
import SwitchboardCore

/// Parsed metadata extracted from a GGUF v2/v3 file header without reading tensor weights.
public struct GGUFHeaderMetadata: Codable, Sendable, Hashable {
    public let version: UInt32
    public let tensorCount: UInt64
    public let metadataKVCount: UInt64
    public let architecture: String?
    public let name: String?
    public let generalType: String?
    public let fileType: UInt32?
    public let quantizationLabel: String?
    public let sizeLabel: String?
    public let parameterCountBillions: Double?
    public let contextLength: Int?
    public let embeddingLength: Int?
    public let blockCount: Int?
    public let headCount: Int?
    public let headCountKV: Int?
    public let quantizationVersion: UInt32?
    public let isProjector: Bool
    public let headerBytesRead: UInt64

    public init(
        version: UInt32,
        tensorCount: UInt64,
        metadataKVCount: UInt64,
        architecture: String? = nil,
        name: String? = nil,
        generalType: String? = nil,
        fileType: UInt32? = nil,
        quantizationLabel: String? = nil,
        sizeLabel: String? = nil,
        parameterCountBillions: Double? = nil,
        contextLength: Int? = nil,
        embeddingLength: Int? = nil,
        blockCount: Int? = nil,
        headCount: Int? = nil,
        headCountKV: Int? = nil,
        quantizationVersion: UInt32? = nil,
        isProjector: Bool = false,
        headerBytesRead: UInt64 = 0
    ) {
        self.version = version
        self.tensorCount = tensorCount
        self.metadataKVCount = metadataKVCount
        self.architecture = architecture
        self.name = name
        self.generalType = generalType
        self.fileType = fileType
        self.quantizationLabel = quantizationLabel
        self.sizeLabel = sizeLabel
        self.parameterCountBillions = parameterCountBillions
        self.contextLength = contextLength
        self.embeddingLength = embeddingLength
        self.blockCount = blockCount
        self.headCount = headCount
        self.headCountKV = headCountKV
        self.quantizationVersion = quantizationVersion
        self.isProjector = isProjector
        self.headerBytesRead = headerBytesRead
    }
}

public enum GGUFParseError: Error, LocalizedError, Sendable, Equatable {
    case fileNotFound(String)
    case invalidMagic
    case unsupportedVersion(UInt32)
    case unexpectedEOF
    case invalidValueType(UInt32)
    case headerTooLarge(limitBytes: UInt64)
    case invalidUTF8String

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let path):
            return "GGUF file not found at '\(path)'."
        case .invalidMagic:
            return "File does not start with GGUF magic bytes."
        case .unsupportedVersion(let version):
            return "Unsupported GGUF version \(version); only v2 and v3 are supported."
        case .unexpectedEOF:
            return "Unexpected end of file while reading GGUF header."
        case .invalidValueType(let raw):
            return "Unknown GGUF metadata value type \(raw)."
        case .headerTooLarge(let limit):
            return "GGUF header exceeded safety limit of \(limit) bytes."
        case .invalidUTF8String:
            return "GGUF header contained an invalid UTF-8 string."
        }
    }
}

/// Fast streaming binary parser for GGUF v2/v3 headers.
/// Reads only the header and KV metadata in small chunks so multi-GB tensor weights are never touched.
public enum GGUFHeaderParser: Sendable {
    public static let magicBytes: [UInt8] = [0x47, 0x47, 0x55, 0x46] // "GGUF"
    /// Hard upper bound on how many bytes of header metadata we will scan before stopping.
    public static let defaultMaxHeaderBytes: UInt64 = 64 * 1024 * 1024 // 64 MiB

    /// Fast 4-byte magic check without parsing KV entries.
    public static func isGGUFFile(atPath path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4), data.count == 4 else { return false }
        return data.elementsEqual(magicBytes)
    }

    /// Parses a GGUF v2/v3 header from a file on disk.
    public static func parse(
        fileAt path: String,
        maxHeaderBytes: UInt64 = defaultMaxHeaderBytes
    ) throws -> GGUFHeaderMetadata {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else {
            throw GGUFParseError.fileNotFound(path)
        }
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var reader = BufferedFileReader(handle: handle, maxBytes: maxHeaderBytes)
        return try parseHeader(
            using: &reader,
            fileSizeBytes: fileSize,
            filenameHint: url.lastPathComponent
        )
    }

    /// Parses a GGUF v2/v3 header directly from in-memory data (useful for unit tests and buffers).
    public static func parse(
        data: Data,
        fileSizeBytes: UInt64? = nil,
        filenameHint: String? = nil,
        maxHeaderBytes: UInt64 = defaultMaxHeaderBytes
    ) throws -> GGUFHeaderMetadata {
        var reader = MemoryReader(data: data, maxBytes: maxHeaderBytes)
        return try parseHeader(
            using: &reader,
            fileSizeBytes: fileSizeBytes ?? UInt64(data.count),
            filenameHint: filenameHint
        )
    }

    // MARK: - Core Binary Parsing

    private enum ValueType: UInt32 {
        case uint8 = 0
        case int8 = 1
        case uint16 = 2
        case int16 = 3
        case uint32 = 4
        case int32 = 5
        case float32 = 6
        case bool = 7
        case string = 8
        case array = 9
        case uint64 = 10
        case int64 = 11
        case float64 = 12

        var fixedByteWidth: UInt64? {
            switch self {
            case .uint8, .int8, .bool: return 1
            case .uint16, .int16: return 2
            case .uint32, .int32, .float32: return 4
            case .uint64, .int64, .float64: return 8
            case .string, .array: return nil
            }
        }
    }

    private enum ParsedValue {
        case string(String)
        case uint64(UInt64)
        case int64(Int64)
        case double(Double)
        case bool(Bool)
        case skipped

        var asString: String? {
            if case .string(let s) = self { return s }
            return nil
        }

        var asUInt32: UInt32? {
            switch self {
            case .uint64(let v) where v <= UInt64(UInt32.max): return UInt32(v)
            case .int64(let v) where v >= 0 && v <= Int64(UInt32.max): return UInt32(v)
            default: return nil
            }
        }

        var asInt: Int? {
            switch self {
            case .uint64(let v) where v <= UInt64(Int.max): return Int(v)
            case .int64(let v): return Int(v)
            default: return nil
            }
        }

        var asDouble: Double? {
            switch self {
            case .double(let d): return d
            case .uint64(let u): return Double(u)
            case .int64(let i): return Double(i)
            default: return nil
            }
        }
    }

    private static func parseHeader<R: ByteReader>(
        using reader: inout R,
        fileSizeBytes: UInt64?,
        filenameHint: String?
    ) throws -> GGUFHeaderMetadata {
        let magic = try reader.readBytes(count: 4)
        guard magic.elementsEqual(magicBytes) else {
            throw GGUFParseError.invalidMagic
        }

        let version = try reader.readUInt32LE()
        guard version == 2 || version == 3 else {
            throw GGUFParseError.unsupportedVersion(version)
        }

        let tensorCount = try reader.readUInt64LE()
        let kvCount = try reader.readUInt64LE()

        var architecture: String?
        var name: String?
        var generalType: String?
        var fileType: UInt32?
        var sizeLabel: String?
        var quantizationVersion: UInt32?
        var explicitParameterCount: Double?

        // Store architecture-prefixed scalar integer fields so we resolve `<arch>.*` even if
        // `general.architecture` appears later in the KV section.
        var contextLengths: [String: Int] = [:]
        var embeddingLengths: [String: Int] = [:]
        var blockCounts: [String: Int] = [:]
        var feedForwardLengths: [String: Int] = [:]
        var headCounts: [String: Int] = [:]
        var headCountsKV: [String: Int] = [:]
        var expertCounts: [String: Int] = [:]
        var vocabSizes: [String: Int] = [:]

        for _ in 0..<kvCount {
            let key = try readGGUFString(using: &reader, maxLength: 4096)
            let rawType = try reader.readUInt32LE()
            guard let valueType = ValueType(rawValue: rawType) else {
                throw GGUFParseError.invalidValueType(rawType)
            }

            let isInterestingKey = isMetadataKeyOfInterest(key)
            if isInterestingKey {
                let value = try readValue(ofType: valueType, using: &reader, keepValue: true)
                switch key {
                case "general.architecture":
                    architecture = value.asString
                case "general.name":
                    name = value.asString
                case "general.type":
                    generalType = value.asString
                case "general.file_type":
                    fileType = value.asUInt32
                case "general.size_label":
                    sizeLabel = value.asString
                case "general.quantization_version":
                    quantizationVersion = value.asUInt32
                case "general.parameter_count":
                    if let rawParams = value.asDouble, rawParams > 0 {
                        explicitParameterCount = rawParams >= 1_000_000 ? rawParams / 1_000_000_000.0 : rawParams
                    }
                default:
                    if key.hasSuffix(".context_length"), let v = value.asInt {
                        contextLengths[key] = v
                    } else if key.hasSuffix(".embedding_length"), let v = value.asInt {
                        embeddingLengths[key] = v
                    } else if key.hasSuffix(".block_count"), let v = value.asInt {
                        blockCounts[key] = v
                    } else if key.hasSuffix(".feed_forward_length"), let v = value.asInt {
                        feedForwardLengths[key] = v
                    } else if key.hasSuffix(".attention.head_count"), let v = value.asInt {
                        headCounts[key] = v
                    } else if key.hasSuffix(".attention.head_count_kv"), let v = value.asInt {
                        headCountsKV[key] = v
                    } else if key.hasSuffix(".expert_count"), let v = value.asInt {
                        expertCounts[key] = v
                    } else if key.hasSuffix(".vocab_size"), let v = value.asInt {
                        vocabSizes[key] = v
                    }
                }
            } else {
                _ = try readValue(ofType: valueType, using: &reader, keepValue: false)
            }
        }

        let contextLength = resolveArchValue(architecture: architecture, suffix: ".context_length", from: contextLengths)
        let embeddingLength = resolveArchValue(architecture: architecture, suffix: ".embedding_length", from: embeddingLengths)
        let blockCount = resolveArchValue(architecture: architecture, suffix: ".block_count", from: blockCounts)
        let feedForwardLength = resolveArchValue(architecture: architecture, suffix: ".feed_forward_length", from: feedForwardLengths)
        let headCount = resolveArchValue(architecture: architecture, suffix: ".attention.head_count", from: headCounts)
        let headCountKV = resolveArchValue(architecture: architecture, suffix: ".attention.head_count_kv", from: headCountsKV)
        let expertCount = resolveArchValue(architecture: architecture, suffix: ".expert_count", from: expertCounts)
        let vocabSize = resolveArchValue(architecture: architecture, suffix: ".vocab_size", from: vocabSizes)

        let quantLabel = fileType.flatMap(quantizationName(forFileType:))
            ?? filenameHint.flatMap(Self.extractQuantizationFromFilename(_:))

        let paramBillions = explicitParameterCount
            ?? sizeLabel.flatMap(Self.parseSizeLabelBillions(_:))
            ?? Self.estimateParametersFromArchitecture(
                blockCount: blockCount,
                embeddingLength: embeddingLength,
                feedForwardLength: feedForwardLength,
                headCount: headCount,
                headCountKV: headCountKV,
                expertCount: expertCount,
                vocabSize: vocabSize
            )
            ?? Self.estimateParametersFromFileSize(
                fileSizeBytes: fileSizeBytes,
                quantizationLabel: quantLabel
            )

        let lowerFilename = filenameHint?.lowercased() ?? ""
        let isProjector = architecture?.lowercased() == "clip"
            || generalType?.lowercased() == "mmproj"
            || lowerFilename.contains("mmproj")

        return GGUFHeaderMetadata(
            version: version,
            tensorCount: tensorCount,
            metadataKVCount: kvCount,
            architecture: architecture,
            name: name,
            generalType: generalType,
            fileType: fileType,
            quantizationLabel: quantLabel,
            sizeLabel: sizeLabel,
            parameterCountBillions: paramBillions,
            contextLength: contextLength,
            embeddingLength: embeddingLength,
            blockCount: blockCount,
            headCount: headCount,
            headCountKV: headCountKV,
            quantizationVersion: quantizationVersion,
            isProjector: isProjector,
            headerBytesRead: reader.bytesRead
        )
    }

    private static func isMetadataKeyOfInterest(_ key: String) -> Bool {
        switch key {
        case "general.architecture",
             "general.name",
             "general.type",
             "general.file_type",
             "general.size_label",
             "general.quantization_version",
             "general.parameter_count":
            return true
        default:
            return key.hasSuffix(".context_length")
                || key.hasSuffix(".embedding_length")
                || key.hasSuffix(".block_count")
                || key.hasSuffix(".feed_forward_length")
                || key.hasSuffix(".attention.head_count")
                || key.hasSuffix(".attention.head_count_kv")
                || key.hasSuffix(".expert_count")
                || key.hasSuffix(".vocab_size")
        }
    }

    private static func resolveArchValue(
        architecture: String?,
        suffix: String,
        from map: [String: Int]
    ) -> Int? {
        if let arch = architecture, let exact = map["\(arch)\(suffix)"] {
            return exact
        }
        return map.values.first
    }

    private static func readGGUFString<R: ByteReader>(
        using reader: inout R,
        maxLength: UInt64
    ) throws -> String {
        let len = try reader.readUInt64LE()
        guard len <= maxLength else {
            throw GGUFParseError.headerTooLarge(limitBytes: maxLength)
        }
        if len == 0 { return "" }
        let bytes = try reader.readBytes(count: Int(len))
        guard let str = String(bytes: bytes, encoding: .utf8) else {
            throw GGUFParseError.invalidUTF8String
        }
        return str
    }

    private static func skipGGUFString<R: ByteReader>(using reader: inout R) throws {
        let len = try reader.readUInt64LE()
        try reader.skip(count: len)
    }

    private static func readValue<R: ByteReader>(
        ofType type: ValueType,
        using reader: inout R,
        keepValue: Bool
    ) throws -> ParsedValue {
        switch type {
        case .uint8:
            let v = try reader.readUInt8()
            return keepValue ? .uint64(UInt64(v)) : .skipped
        case .int8:
            let v = Int8(bitPattern: try reader.readUInt8())
            return keepValue ? .int64(Int64(v)) : .skipped
        case .uint16:
            let v = try reader.readUInt16LE()
            return keepValue ? .uint64(UInt64(v)) : .skipped
        case .int16:
            let v = Int16(bitPattern: try reader.readUInt16LE())
            return keepValue ? .int64(Int64(v)) : .skipped
        case .uint32:
            let v = try reader.readUInt32LE()
            return keepValue ? .uint64(UInt64(v)) : .skipped
        case .int32:
            let v = Int32(bitPattern: try reader.readUInt32LE())
            return keepValue ? .int64(Int64(v)) : .skipped
        case .float32:
            let bits = try reader.readUInt32LE()
            return keepValue ? .double(Double(Float(bitPattern: bits))) : .skipped
        case .bool:
            let v = try reader.readUInt8()
            return keepValue ? .bool(v != 0) : .skipped
        case .string:
            if keepValue {
                return .string(try readGGUFString(using: &reader, maxLength: 65_536))
            } else {
                try skipGGUFString(using: &reader)
                return .skipped
            }
        case .uint64:
            let v = try reader.readUInt64LE()
            return keepValue ? .uint64(v) : .skipped
        case .int64:
            let v = Int64(bitPattern: try reader.readUInt64LE())
            return keepValue ? .int64(v) : .skipped
        case .float64:
            let bits = try reader.readUInt64LE()
            return keepValue ? .double(Double(bitPattern: bits)) : .skipped
        case .array:
            let rawElemType = try reader.readUInt32LE()
            guard let elemType = ValueType(rawValue: rawElemType) else {
                throw GGUFParseError.invalidValueType(rawElemType)
            }
            let count = try reader.readUInt64LE()
            if let width = elemType.fixedByteWidth {
                let (totalBytes, overflow) = count.multipliedReportingOverflow(by: width)
                if overflow {
                    throw GGUFParseError.headerTooLarge(limitBytes: reader.maxBytes)
                }
                try reader.skip(count: totalBytes)
            } else if elemType == .string {
                for _ in 0..<count {
                    try skipGGUFString(using: &reader)
                }
            } else {
                for _ in 0..<count {
                    _ = try readValue(ofType: elemType, using: &reader, keepValue: false)
                }
            }
            return .skipped
        }
    }

    // MARK: - Quantization & Parameter Estimation Helpers

    /// Maps llama.cpp `llama_ftype` integer values from `general.file_type` to human-readable quant labels.
    public static func quantizationName(forFileType fileType: UInt32) -> String? {
        switch fileType {
        case 0: return "F32"
        case 1: return "F16"
        case 2: return "Q4_0"
        case 3: return "Q4_1"
        case 7: return "Q8_0"
        case 8: return "Q5_0"
        case 9: return "Q5_1"
        case 10: return "Q2_K"
        case 11: return "Q3_K_S"
        case 12: return "Q3_K_M"
        case 13: return "Q3_K_L"
        case 14: return "Q4_K_S"
        case 15: return "Q4_K_M"
        case 16: return "Q5_K_S"
        case 17: return "Q5_K_M"
        case 18: return "Q6_K"
        case 19: return "IQ2_XXS"
        case 20: return "IQ2_XS"
        case 21: return "Q2_K_S"
        case 22: return "IQ3_XS"
        case 23: return "IQ3_XXS"
        case 24: return "IQ1_S"
        case 25: return "IQ4_NL"
        case 26: return "IQ3_S"
        case 27: return "IQ3_M"
        case 28: return "IQ2_S"
        case 29: return "IQ2_M"
        case 30: return "IQ4_XS"
        case 31: return "IQ1_M"
        case 32: return "BF16"
        case 36: return "TQ1_0"
        case 37: return "TQ2_0"
        case 38: return "MXFP4"
        default: return nil
        }
    }

    /// Parses GGUF `general.size_label` strings like `"8B"`, `"70B"`, `"35B-A3B"`, `"4.5B"`, `"8x7B"`, `"135M"`.
    public static func parseSizeLabelBillions(_ label: String) -> Double? {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return nil }

        // Handle MoE multiplier like "8X7B"
        if let xRange = trimmed.range(of: "X") {
            let lhs = String(trimmed[..<xRange.lowerBound])
            let rhs = String(trimmed[xRange.upperBound...])
            if let mult = Double(lhs), let perExpert = parseSingleMagnitudeBillions(rhs) {
                return (mult * perExpert * 100).rounded() / 100
            }
        }

        // Take leading token before hyphen (e.g. "35B-A3B" -> "35B")
        let primary = trimmed.split(separator: "-").first.map(String.init) ?? trimmed
        return parseSingleMagnitudeBillions(primary)
    }

    private static func parseSingleMagnitudeBillions(_ token: String) -> Double? {
        if token.hasSuffix("B"), let val = Double(token.dropLast()) {
            return val
        }
        if token.hasSuffix("M"), let val = Double(token.dropLast()) {
            return val / 1000.0
        }
        if token.hasSuffix("T"), let val = Double(token.dropLast()) {
            return val * 1000.0
        }
        return nil
    }

    /// Extracts common quantization tokens from a GGUF filename when `general.file_type` is absent.
    public static func extractQuantizationFromFilename(_ filename: String) -> String? {
        let upper = filename.uppercased()
        let knownTokens = [
            "IQ1_S", "IQ1_M", "IQ2_XXS", "IQ2_XS", "IQ2_S", "IQ2_M",
            "IQ3_XXS", "IQ3_XS", "IQ3_S", "IQ3_M", "IQ4_XS", "IQ4_NL",
            "Q2_K_S", "Q2_K", "Q3_K_S", "Q3_K_M", "Q3_K_L",
            "Q4_K_S", "Q4_K_M", "Q4_0", "Q4_1",
            "Q5_K_S", "Q5_K_M", "Q5_0", "Q5_1",
            "Q6_K", "Q8_0", "BF16", "F16", "F32", "MXFP4", "NVFP4", "TQ1_0", "TQ2_0",
        ]
        for token in knownTokens {
            if upper.contains(token) {
                return token
            }
        }
        return nil
    }

    private static func estimateParametersFromArchitecture(
        blockCount: Int?,
        embeddingLength: Int?,
        feedForwardLength: Int?,
        headCount: Int?,
        headCountKV: Int?,
        expertCount: Int?,
        vocabSize: Int?
    ) -> Double? {
        guard let layers = blockCount, let dim = embeddingLength, layers > 0, dim > 0 else {
            return nil
        }
        let d = Double(dim)
        let ffn = Double(feedForwardLength ?? (dim * 4))
        let experts = Double(max(1, expertCount ?? 1))
        let kvRatio: Double
        if let h = headCount, let hkv = headCountKV, h > 0, hkv > 0 {
            kvRatio = Double(hkv) / Double(h)
        } else {
            kvRatio = 1.0
        }
        // Attention (Q + O + K + V): 2*d^2 + 2*d^2*kvRatio
        let attnPerLayer = 2.0 * d * d * (1.0 + kvRatio)
        // SwiGLU MLP (gate, up, down): 3 * d * ffn * experts
        let mlpPerLayer = 3.0 * d * ffn * experts
        let vocab = Double(vocabSize ?? 32_000)
        // Embeddings + LM head
        let embParams = 2.0 * vocab * d
        let total = Double(layers) * (attnPerLayer + mlpPerLayer) + embParams
        let billions = total / 1_000_000_000.0
        guard billions > 0.01 else { return nil }
        return (billions * 100).rounded() / 100
    }

    private static func estimateParametersFromFileSize(
        fileSizeBytes: UInt64?,
        quantizationLabel: String?
    ) -> Double? {
        guard let size = fileSizeBytes, size >= 10_000_000 else { return nil }
        let bitsPerWeight = approximateBitsPerWeight(for: quantizationLabel)
        let bytesPerParam = bitsPerWeight / 8.0
        let billions = (Double(size) / bytesPerParam) / 1_000_000_000.0
        guard billions > 0.01 else { return nil }
        return (billions * 100).rounded() / 100
    }

    private static func approximateBitsPerWeight(for quant: String?) -> Double {
        guard let q = quant?.uppercased() else { return 4.8 }
        if q.contains("F32") { return 32.0 }
        if q.contains("F16") || q.contains("BF16") { return 16.0 }
        if q.contains("Q8") { return 8.5 }
        if q.contains("Q6") { return 6.6 }
        if q.contains("Q5") { return 5.7 }
        if q.contains("Q4") || q.contains("IQ4") || q.contains("FP4") { return 4.8 }
        if q.contains("Q3") || q.contains("IQ3") { return 3.8 }
        if q.contains("Q2") || q.contains("IQ2") { return 2.8 }
        if q.contains("IQ1") || q.contains("TQ1") { return 1.8 }
        return 4.8
    }
}

// MARK: - Low-Overhead Streaming Readers

private protocol ByteReader {
    var bytesRead: UInt64 { get }
    var maxBytes: UInt64 { get }
    mutating func readBytes(count: Int) throws -> [UInt8]
    mutating func readUInt8() throws -> UInt8
    mutating func readUInt16LE() throws -> UInt16
    mutating func readUInt32LE() throws -> UInt32
    mutating func readUInt64LE() throws -> UInt64
    mutating func skip(count: UInt64) throws
}

private extension ByteReader {
    mutating func readUInt8() throws -> UInt8 {
        let bytes = try readBytes(count: 1)
        return bytes[0]
    }

    mutating func readUInt16LE() throws -> UInt16 {
        let b = try readBytes(count: 2)
        return UInt16(b[0]) | (UInt16(b[1]) << 8)
    }

    mutating func readUInt32LE() throws -> UInt32 {
        let b = try readBytes(count: 4)
        return UInt32(b[0])
            | (UInt32(b[1]) << 8)
            | (UInt32(b[2]) << 16)
            | (UInt32(b[3]) << 24)
    }

    mutating func readUInt64LE() throws -> UInt64 {
        let b = try readBytes(count: 8)
        return UInt64(b[0])
            | (UInt64(b[1]) << 8)
            | (UInt64(b[2]) << 16)
            | (UInt64(b[3]) << 24)
            | (UInt64(b[4]) << 32)
            | (UInt64(b[5]) << 40)
            | (UInt64(b[6]) << 48)
            | (UInt64(b[7]) << 56)
    }
}

private struct BufferedFileReader: ByteReader {
    private let handle: FileHandle
    private let chunkSize: Int = 65_536
    private var buffer: [UInt8] = []
    private var cursor: Int = 0
    private(set) var bytesRead: UInt64 = 0
    let maxBytes: UInt64

    init(handle: FileHandle, maxBytes: UInt64) {
        self.handle = handle
        self.maxBytes = maxBytes
    }

    mutating func readBytes(count: Int) throws -> [UInt8] {
        guard count >= 0 else { throw GGUFParseError.unexpectedEOF }
        let (newTotal, overflow) = bytesRead.addingReportingOverflow(UInt64(count))
        if overflow || newTotal > maxBytes {
            throw GGUFParseError.headerTooLarge(limitBytes: maxBytes)
        }
        if count == 0 { return [] }

        var result = [UInt8]()
        result.reserveCapacity(count)

        var remaining = count
        while remaining > 0 {
            let available = buffer.count - cursor
            if available == 0 {
                try refill()
                if buffer.isEmpty {
                    throw GGUFParseError.unexpectedEOF
                }
                continue
            }
            let take = min(available, remaining)
            result.append(contentsOf: buffer[cursor..<(cursor + take)])
            cursor += take
            remaining -= take
            bytesRead += UInt64(take)
        }
        return result
    }

    mutating func skip(count: UInt64) throws {
        if count == 0 { return }
        let (newTotal, overflow) = bytesRead.addingReportingOverflow(count)
        if overflow || newTotal > maxBytes {
            throw GGUFParseError.headerTooLarge(limitBytes: maxBytes)
        }

        let available = UInt64(buffer.count - cursor)
        if count <= available {
            cursor += Int(count)
            bytesRead += count
            return
        }

        let seekAhead = count - available
        buffer.removeAll(keepingCapacity: true)
        cursor = 0

        let currentOffset = try handle.offset()
        let (targetOffset, seekOverflow) = currentOffset.addingReportingOverflow(seekAhead)
        if seekOverflow {
            throw GGUFParseError.unexpectedEOF
        }
        try handle.seek(toOffset: targetOffset)
        bytesRead += count
    }

    private mutating func refill() throws {
        let data = try handle.read(upToCount: chunkSize) ?? Data()
        buffer = [UInt8](data)
        cursor = 0
    }
}

private struct MemoryReader: ByteReader {
    private let bytes: [UInt8]
    private var cursor: Int = 0
    private(set) var bytesRead: UInt64 = 0
    let maxBytes: UInt64

    init(data: Data, maxBytes: UInt64) {
        self.bytes = [UInt8](data)
        self.maxBytes = maxBytes
    }

    mutating func readBytes(count: Int) throws -> [UInt8] {
        guard count >= 0 else { throw GGUFParseError.unexpectedEOF }
        let (newTotal, overflow) = bytesRead.addingReportingOverflow(UInt64(count))
        if overflow || newTotal > maxBytes {
            throw GGUFParseError.headerTooLarge(limitBytes: maxBytes)
        }
        guard cursor + count <= bytes.count else {
            throw GGUFParseError.unexpectedEOF
        }
        let slice = Array(bytes[cursor..<(cursor + count)])
        cursor += count
        bytesRead += UInt64(count)
        return slice
    }

    mutating func skip(count: UInt64) throws {
        let (newTotal, overflow) = bytesRead.addingReportingOverflow(count)
        if overflow || newTotal > maxBytes {
            throw GGUFParseError.headerTooLarge(limitBytes: maxBytes)
        }
        guard count <= UInt64(bytes.count - cursor) else {
            throw GGUFParseError.unexpectedEOF
        }
        cursor += Int(count)
        bytesRead += count
    }
}
