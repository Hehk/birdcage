import BirdcageClient
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

let usage = "Usage: birdcage-client sync | send TEXT [SESSION] | list | messages SESSION"
let args = Array(CommandLine.arguments.dropFirst())
let env = ProcessInfo.processInfo.environment

do {
    switch (args.first, args.count) {
    case ("sync", 1), ("send", 2...3), ("list", 1), ("messages", 2): break
    default:
        FileHandle.standardError.write(Data("\(usage)\n".utf8))
        exit(2)
    }
    guard let address = env["BIRDCAGE_URL"], let server = URL(string: address),
          let path = env["BIRDCAGE_DB"], !path.isEmpty else {
        FileHandle.standardError.write(Data("Set BIRDCAGE_URL and BIRDCAGE_DB\n".utf8))
        exit(2)
    }
    let client = try BirdcageClient(serverURL: server, databaseURL: URL(fileURLWithPath: path), apiToken: env["BIRDCAGE_API_TOKEN"])
    switch args[0] {
    case "sync": print(try await client.sync())
    case "send": try await client.send(args[1], sessionID: args.count == 3 ? args[2] : nil)
    case "list": try printJSON(await client.sessions())
    case "messages": try printJSON(await client.messages(sessionID: args[1]))
    default: break
    }
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}

func printJSON(_ value: some Encodable) throws {
    print(String(decoding: try JSONEncoder().encode(value), as: UTF8.self))
}
