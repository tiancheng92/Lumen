import os

// Only fixed event names, numeric status codes and allowlisted helper stages go into the log.
enum LumenLog {
    private static let subsystem = "local.lumen.launcher"
    static let assistant = Logger(subsystem: subsystem, category: "assistant")
    static let ocr = Logger(subsystem: subsystem, category: "ocr")
    static let passwords = Logger(subsystem: subsystem, category: "passwords")
    static let index = Logger(subsystem: subsystem, category: "index")
    static let recording = Logger(subsystem: subsystem, category: "recording")
    static let window = Logger(subsystem: subsystem, category: "window")
    static let media = Logger(subsystem: subsystem, category: "media")
    static let codex = Logger(subsystem: subsystem, category: "codex")
    static let network = Logger(subsystem: subsystem, category: "network")
}
