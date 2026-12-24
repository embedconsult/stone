import SwiftUI
import WebKit

/// Runs a WebAssembly module through StoneWasm (WAMR, built into the app):
/// a fresh CGI instance per request. Only the last keyed module stays
/// loaded to limit memory use (about 21 MB for Console).
enum WasmRunner {
    struct Result {
        let code: Int32
        let output: String
        let error: String
        /// What the module wrote, byte for byte: a page may be binary (the
        /// Lab's compiler.wasm starts "\0asm"), which `output`, as text,
        /// can't carry. PluginSchemeHandler.response serves these.
        let bytes: Data
        var times = stone_wasm_times()
        var queueMS = 0.0
        /// PluginHost.run's read of the login's capabilities from Fossil.
        var fossilMS = 0.0

        init(code: Int32, output: String, error: String, bytes: Data? = nil) {
            self.code = code
            self.output = output
            self.error = error
            self.bytes = bytes ?? Data(output.utf8)
        }

        /// The page: the output after its CGI headers.
        var body: String {
            for separator in ["\r\n\r\n", "\n\n"] {
                if let range = output.range(of: separator) { return String(output[range.upperBound...]) }
            }
            return output
        }
    }

    /// The small test module shipped in the app (StoneWasmHello.h).
    static var hello: [UInt8] {
        var size: UInt32 = 0
        guard let bytes = stone_wasm_hello_module(&size) else { return [] }
        return Array(UnsafeBufferPointer(start: bytes, count: Int(size)))
    }

    /// Runs `module` once; `host` answers its imports (PluginHost), given
    /// `context` with each call.
    static func run(_ module: [UInt8], key: String? = nil, env: [String] = [], input: String = "",
                    host: stone_wasm_host_fn? = nil, context: UnsafeMutableRawPointer? = nil) -> Result {
        let strings = env.map { strdup($0) }
        defer { strings.forEach { free($0) } }
        let pointers: [UnsafePointer<CChar>?] = strings.map { $0.map { UnsafePointer($0) } }
        var out: UnsafeMutablePointer<CChar>?
        var outLength: UInt32 = 0
        var err: UnsafeMutablePointer<CChar>?
        var times = stone_wasm_times()
        let code = module.withUnsafeBufferPointer { moduleBytes in
            pointers.withUnsafeBufferPointer { envp in
                input.withCString { inputChars -> Int32 in
                    func runWithKey(_ keyPointer: UnsafePointer<CChar>?) -> Int32 {
                        stone_wasm_run_hosted_len_keyed(moduleBytes.baseAddress, UInt32(module.count),
                                                       envp.baseAddress, Int32(env.count), inputChars,
                                                       UInt32(input.utf8.count), host, context,
                                                       &out, &outLength, &err, &times, keyPointer)
                    }
                    if let key { return key.withCString { runWithKey($0) } }
                    return runWithKey(nil)
                }
            }
        }
        let bytes = out.map { Data(bytes: $0, count: Int(outLength)) } ?? Data()
        let output = out.map { String(cString: $0) } ?? ""
        let error = err.map { String(cString: $0) } ?? ""
        free(out)
        free(err)
        var result = Result(code: code, output: output, error: error, bytes: bytes)
        result.times = times
        return result
    }
}

/// Settings > WebAssembly Test: runs the test module and shows its page,
/// to show WAMR works on this phone (Stone Media plugin plan, step 1a).
struct WasmTestView: View {
    @State private var page: String?
    @State private var problem: String?

    var body: some View {
        Group {
            if let page {
                HTMLPage(html: page)
            } else if let problem {
                ContentUnavailableView("The module didn't run", systemImage: "exclamationmark.triangle",
                                       description: Text(problem))
            } else {
                ProgressView()
            }
        }
        .navigationTitle("WebAssembly Test")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            let result = await Task.detached {
                WasmRunner.run(WasmRunner.hello, env: ["REQUEST_METHOD=GET", "PATH_INFO=/"])
            }.value
            if result.code == 0 {
                page = result.body
            } else {
                problem = "Exit \(result.code). \(result.error)"
            }
        }
    }
}

/// HTML shown in a web view.
private struct HTMLPage: UIViewRepresentable {
    let html: String

    func makeUIView(context: Context) -> WKWebView { WKWebView() }

    func updateUIView(_ view: WKWebView, context: Context) {
        view.loadHTMLString(html, baseURL: nil)
    }
}
