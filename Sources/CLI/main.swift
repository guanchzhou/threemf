import Foundation
#if canImport(ThreeMFCore)
    import ThreeMFCore
#endif

// MARK: - Entry point

do {
    let command = try CLI.parseCommand(arguments: CommandLine.arguments)
    switch command {
    case .help:
        CLI.printUsage()
        exit(0)
    case .version:
        CLI.printVersion()
        exit(0)
    case let .info(file):
        try CLI.info(file: file)
    case let .plateInfo(file, number):
        try CLI.plateInfo(file: file, number: number)
    case let .validate(file):
        try CLI.validate(file: file)
    case let .thumbnail(input, output, size, useCache, plate):
        try CLI.thumbnail(
            input: input,
            output: output,
            size: size,
            useCache: useCache,
            plate: plate
        )
    case let .batch(action, files):
        try await CLI.batch(action: action, files: files)
    }
} catch let error as CLIError where error.isUsageError {
    let msg = UntrustedTextSanitizer.terminalSafe(error.localizedDescription)
    FileHandle.standardError.write(Data("error: \(msg)\n".utf8))
    exit(2)
} catch {
    let msg = UntrustedTextSanitizer.terminalSafe(error.localizedDescription)
    FileHandle.standardError.write(Data("error: \(msg)\n".utf8))
    exit(1)
}
