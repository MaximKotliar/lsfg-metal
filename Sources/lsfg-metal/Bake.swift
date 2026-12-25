import Foundation
import LSFGCore
import Synchronization

/// Baked libraries load on macOS 15 and later; without this the compiler targets the Mac that bakes them, and an
/// older macOS refuses the library.
let minimumOS = "-mmacosx-version-min=15.0"

/// Builds the pre-baked kernel library: every LSFG 3.1 shader with its weights lifted out into
/// zeroed function constants, translated (SPIRV-Cross) and compiled once. The output contains no
/// weights; at runtime LSFGKernels(bakedDirectory:dll:ids:) fills them in from the user's DLL.
private func findTool(_ name: String, envKey: String? = nil) -> URL? {
    let fm = FileManager.default
    if let envKey, let p = ProcessInfo.processInfo.environment[envKey], fm.isExecutableFile(atPath: p) {
        return URL(fileURLWithPath: p)
    }
    var dirs = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
    if let path = ProcessInfo.processInfo.environment["PATH"] {
        dirs.append(contentsOf: path.split(separator: ":").map(String.init))
    }
    return dirs.map { URL(fileURLWithPath: $0).appending(path: name) }
        .first { fm.isExecutableFile(atPath: $0.path) }
}

func bake(dll: URL, out: URL) throws -> Int {
    guard let spirvCross = findTool("spirv-cross", envKey: "SPIRV_CROSS") else { throw LSFGError.metal("spirv-cross not found (brew install spirv-cross)") }
    let xcrun = URL(fileURLWithPath: "/usr/bin/xcrun")
    func run(_ exe: URL, _ args: [String]) throws {
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw LSFGError.metal("\(exe.lastPathComponent) failed: \(String(decoding: output, as: UTF8.self).suffix(400))")
        }
    }

    let spirv = try LSFGShaderLibrary(dll: dll).spirv
    let ids = [true, false].flatMap { fp16 in [true, false].flatMap { LSFG31Shaders.allIDs(fp16: fp16, performance: $0) } }
    let unique = Array(Set(ids)).sorted()
    let work = out.appending(path: "work")
    try? FileManager.default.removeItem(at: work)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

    let entries = Mutex<[String: BakedManifest.Entry]>([:])
    let failure = Mutex<String?>(nil)
    DispatchQueue.concurrentPerform(iterations: unique.count) { i in
        let id = unique[i]
        do {
            guard let code = spirv[id], let size = SPIRVConstants.localSize(code) else { throw LSFGError.metal("shader \(id) missing") }
            let lifted = try SPIRVConstants.lift(code)
            let spv = work.appending(path: "\(id).spv"), msl = work.appending(path: "\(id).metal")
            try lifted.skeleton.write(to: spv)
            try run(spirvCross, [spv.path, "--msl", "--msl-version", "30000", "--msl-decoration-binding",
                                 "--rename-entry-point", "main", "lsfg_\(id)", "comp", "--output", msl.path])
            try SPIRVConstants.fixUpMSL(String(contentsOf: msl, encoding: .utf8)).write(to: msl, atomically: true, encoding: .utf8)
            try run(xcrun, ["-sdk", "macosx", "metal", "-std=metal3.0", "-O3", minimumOS, "-c", msl.path,
                            "-o", work.appending(path: "\(id).air").path])
            entries.withLock {
                $0[String(id)] = BakedManifest.Entry(hash: lifted.structureHash, constants: lifted.constants.count,
                                                     group: [size.0, size.1, size.2])
            }
        } catch {
            failure.withLock { $0 = "\(error)" }
        }
    }
    if let message = failure.withLock({ $0 }) { throw LSFGError.metal(message) }

    try run(xcrun, ["-sdk", "macosx", "metallib"] + unique.map { work.appending(path: "\($0).air").path }
                   + ["-o", out.appending(path: LSFGKernels.skeletonLibraryName).path])
    var manifest = BakedManifest()
    manifest.kernels = entries.withLock { $0 }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(manifest).write(to: out.appending(path: LSFGKernels.manifestName))
    try FileManager.default.removeItem(at: work)
    return unique.count
}

/// Builds the pre-baked DXBC kernel library (Lossless Scaling's upscalers: LS1, FSR, CAS, bicubic, ids given) the
/// same way, from DXBC: each float immediate is replaced with a unique sentinel, dxbc-spirv translates the shader,
/// and the sentinels in the lifted constants say which immediate each function constant comes from. The output holds
/// no weights; at runtime DXBCConstants.constants reads them from the user's DLL. Needs dxbc_compiler (dxbc-spirv).
func bakeDXBC(dll: URL, out: URL, ids: [UInt32], dxbcCompiler: URL) throws -> Int {
    guard let spirvCross = findTool("spirv-cross", envKey: "SPIRV_CROSS") else {
        throw LSFGError.metal("spirv-cross not found (brew install spirv-cross)")
    }
    let xcrun = URL(fileURLWithPath: "/usr/bin/xcrun")
    func run(_ exe: URL, _ args: [String]) throws {
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw LSFGError.metal("\(exe.lastPathComponent) failed: \(String(decoding: output, as: UTF8.self).suffix(400))")
        }
    }

    let shaders = Dictionary(uniqueKeysWithValues: try LSFGShaderLibrary(dll: dll).entries.map { ($0.resourceID, $0.shader) })
    let work = out.appending(path: "work-dxbc")
    try? FileManager.default.removeItem(at: work)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

    let entries = Mutex<[String: BakedManifest.Entry]>([:])
    let failure = Mutex<String?>(nil)
    DispatchQueue.concurrentPerform(iterations: ids.count) { n in
        let id = ids[n]
        do {
            guard let shader = shaders[id], let group = shader.threadGroupSize else { throw LSFGError.metal("DXBC shader \(id) missing") }
            let dxbc = shader.bytes
            let size = (Int(group.0), Int(group.1), Int(group.2))
            let immediates = try DXBCConstants.immediates(dxbc)
            guard immediates.count <= DXBCConstants.maxSentinels else { throw LSFGError.metal("shader \(id): too many immediates") }
            let sentinels = work.appending(path: "\(id).dxbc"), spv = work.appending(path: "\(id).spv")
            try DXBCConstants.withSentinels(dxbc).write(to: sentinels)
            try run(dxbcCompiler, [sentinels.path, "--spv", spv.path])
            let code = try Data(contentsOf: spv)
            let lifted = try SPIRVConstants.lift(code, moveComposites: false)
            var seen = Set<Int>()
            let slots = try lifted.constants.map { c -> BakedManifest.Slot in
                if let i = DXBCConstants.sentinelIndex(c.value), i < immediates.count {
                    guard seen.insert(i).inserted else { throw LSFGError.metal("shader \(id): immediate \(i) became two constants") }
                    return BakedManifest.Slot(i: i, half: c.kind == .half)
                }
                guard abs(c.value) < 4000 else { throw LSFGError.metal("shader \(id): constant \(c.value) looks like a mangled sentinel") }
                return BakedManifest.Slot(fixed: c.bits, half: c.kind == .half)
            }
            let skeleton = work.appending(path: "\(id).skeleton.spv"), msl = work.appending(path: "\(id).metal")
            try lifted.skeleton.write(to: skeleton)
            try run(spirvCross, [skeleton.path, "--msl", "--msl-version", "30000", "--msl-decoration-binding",
                                 "--rename-entry-point", "main", "lsfg_\(id)", "comp", "--output", msl.path])
            // SPIRV-Cross marks DXBC's precise-multiply helpers optnone; they stay exact without it, and inline.
            var source = SPIRVConstants.fixUpMSL(try String(contentsOf: msl, encoding: .utf8))
                .replacingOccurrences(of: "[[clang::optnone]] ", with: "")
            // dxbc-spirv declares the group size with LocalSizeId; SPIRV-Cross then uses gl_WorkGroupSize undeclared
            if source.contains("gl_WorkGroupSize"), !source.contains("gl_WorkGroupSize =") {
                source = source.replacingOccurrences(of: "using namespace metal;",
                    with: "using namespace metal;\nconstant uint3 gl_WorkGroupSize = uint3(\(size.0)u, \(size.1)u, \(size.2)u);")
            }
            try source.write(to: msl, atomically: true, encoding: .utf8)
            try run(xcrun, ["-sdk", "macosx", "metal", "-std=metal3.0", "-O3", minimumOS, "-c", msl.path,
                            "-o", work.appending(path: "\(id).air").path])
            let hash = try DXBCConstants.structureHash(dxbc)
            entries.withLock {
                $0[String(id)] = BakedManifest.Entry(hash: hash, constants: slots.count,
                                                     group: [size.0, size.1, size.2], slots: slots)
            }
        } catch {
            failure.withLock { $0 = "\(error)" }
        }
    }
    if let message = failure.withLock({ $0 }) { throw LSFGError.metal(message) }

    try run(xcrun, ["-sdk", "macosx", "metallib"] + ids.map { work.appending(path: "\($0).air").path }
                   + ["-o", out.appending(path: LSFGKernels.dxbcSkeletonLibraryName).path])
    var manifest = BakedManifest()
    manifest.kernels = entries.withLock { $0 }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(manifest).write(to: out.appending(path: LSFGKernels.dxbcManifestName))
    if ProcessInfo.processInfo.environment["LSFG_BAKE_KEEP"] == nil { try FileManager.default.removeItem(at: work) }   // keep: to inspect
    return ids.count
}

/// Builds the pre-baked DXBC LSFG 3.1 kernel library (IDs 255..302) for Lossless.dll 3.3.0+,
/// which dropped SPIR-V resources 303..400. Lifts both float-op and `mov` float immediates into
/// zeroed function constants and remaps DXBC register bindings onto LSFG31's Metal argument table.
func bakeLSFGDXBC(dll: URL, out: URL, dxbcCompiler: URL) throws -> Int {
    guard let spirvCross = findTool("spirv-cross", envKey: "SPIRV_CROSS") else {
        throw LSFGError.metal("spirv-cross not found (set SPIRV_CROSS or install spirv-cross)")
    }
    let xcrun = URL(fileURLWithPath: "/usr/bin/xcrun")
    func run(_ exe: URL, _ args: [String]) throws {
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        try p.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw LSFGError.metal("\(exe.lastPathComponent) failed: \(String(decoding: output, as: UTF8.self).suffix(400))")
        }
    }

    let ids = Array(LSFG31Shaders.allDXBCIDs(performance: false).union(LSFG31Shaders.allDXBCIDs(performance: true))).sorted()
    let shaders = Dictionary(uniqueKeysWithValues: try LSFGShaderLibrary(dll: dll).entries.map { ($0.resourceID, $0.shader) })
    let work = out.appending(path: "work-lsfg-dxbc")
    try? FileManager.default.removeItem(at: work)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

    let entries = Mutex<[String: BakedManifest.Entry]>([:])
    let failure = Mutex<String?>(nil)
    DispatchQueue.concurrentPerform(iterations: ids.count) { n in
        let id = ids[n]
        do {
            guard let shader = shaders[id], let group = shader.threadGroupSize else {
                throw LSFGError.metal("LSFG DXBC shader \(id) missing")
            }
            let dxbc = shader.bytes
            let size = (Int(group.0), Int(group.1), Int(group.2))
            let immediates = try DXBCConstants.immediates(dxbc, includeMovFloats: true)
            guard immediates.count <= DXBCConstants.maxSentinels else {
                throw LSFGError.metal("shader \(id): too many immediates (\(immediates.count))")
            }
            let sentinels = work.appending(path: "\(id).dxbc"), spv = work.appending(path: "\(id).spv")
            try DXBCConstants.withSentinels(dxbc, includeMovFloats: true).write(to: sentinels)
            try run(dxbcCompiler, [sentinels.path, "--spv", spv.path])
            let code = try Data(contentsOf: spv)
            let lifted = try SPIRVConstants.lift(code, moveComposites: false)
            let slots = try lifted.constants.map { c -> BakedManifest.Slot in
                if let i = DXBCConstants.sentinelIndex(c.value), i < immediates.count {
                    return BakedManifest.Slot(i: i, half: c.kind == .half)
                }
                guard abs(c.value) < 4000 else {
                    throw LSFGError.metal("shader \(id): constant \(c.value) looks like a mangled sentinel")
                }
                return BakedManifest.Slot(fixed: c.bits, half: c.kind == .half)
            }
            let skeleton = work.appending(path: "\(id).skeleton.spv"), msl = work.appending(path: "\(id).metal")
            try lifted.skeleton.write(to: skeleton)
            try run(spirvCross, [skeleton.path, "--msl", "--msl-version", "30000", "--msl-decoration-binding",
                                 "--rename-entry-point", "main", "lsfg_\(id)", "comp", "--output", msl.path])
            // Replace SPIRV-Cross _tmp wrapper constants directly (without applying Vulkan 16+/32+ shifts).
            var source = try String(contentsOf: msl, encoding: .utf8).replacing(
                /constant (\w+) (\w+)_tmp \[\[function_constant\((\d+)\)\]\];\nconstant \w+ \w+ = is_function_constant_defined\(\w+_tmp\) \? \w+_tmp : [^;]+;/
            ) { m in "constant \(m.output.1) \(m.output.2) [[function_constant(\(m.output.3))]];" }
            source = source.replacingOccurrences(of: "[[clang::optnone]] ", with: "")
            if source.contains("gl_WorkGroupSize"), !source.contains("gl_WorkGroupSize =") {
                source = source.replacingOccurrences(of: "using namespace metal;",
                    with: "using namespace metal;\nconstant uint3 gl_WorkGroupSize = uint3(\(size.0)u, \(size.1)u, \(size.2)u);")
            }
            // Remap DXBC register names to LSFG31's fixed Metal argument table.
            source = source.replacing(/\bcb(\d+)\s+\[\[buffer\(\d+\)\]\]/) { m in
                "cb\(m.output.1) [[buffer(\(m.output.1))]]"
            }
            source = source.replacing(/\bs(\d+)\s+\[\[sampler\(\d+\)\]\]/) { m in
                "s\(m.output.1) [[sampler(\(m.output.1))]]"
            }
            source = source.replacing(/\bt(\d+)\s+\[\[texture\(\d+\)\]\]/) { m in
                "t\(m.output.1) [[texture(\(m.output.1))]]"
            }
            source = source.replacing(/\bu(\d+)\s+\[\[texture\(\d+\)\]\]/) { m in
                let idx = (Int(m.output.1) ?? 0) + 16
                return "u\(m.output.1) [[texture(\(idx))]]"
            }
            try source.write(to: msl, atomically: true, encoding: .utf8)
            try run(xcrun, ["-sdk", "macosx", "metal", "-std=metal3.0", "-O3", minimumOS, "-c", msl.path,
                            "-o", work.appending(path: "\(id).air").path])
            let hash = try DXBCConstants.structureHash(dxbc, includeMovFloats: true)
            entries.withLock {
                $0[String(id)] = BakedManifest.Entry(hash: hash, constants: slots.count,
                                                     group: [size.0, size.1, size.2], slots: slots)
            }
        } catch {
            failure.withLock { $0 = "shader \(id): \(error)" }
        }
    }
    if let message = failure.withLock({ $0 }) { throw LSFGError.metal(message) }

    try run(xcrun, ["-sdk", "macosx", "metallib"] + ids.map { work.appending(path: "\($0).air").path }
                   + ["-o", out.appending(path: LSFGKernels.lsfgDXBCSkeletonLibraryName).path])
    var manifest = BakedManifest()
    manifest.kernels = entries.withLock { $0 }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(manifest).write(to: out.appending(path: LSFGKernels.lsfgDXBCManifestName))
    if ProcessInfo.processInfo.environment["LSFG_BAKE_KEEP"] == nil { try FileManager.default.removeItem(at: work) }
    return ids.count
}
