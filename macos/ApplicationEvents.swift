import AppKit
import Carbon.HIToolbox

struct ApplicationEvents: Sendable {
    let pid: pid_t
    var timeout: TimeInterval = 0.5
    typealias Descriptor = NSAppleEventDescriptor

    func permission(prompt: Bool) -> OSStatus {
        let target = Descriptor(processIdentifier: pid)
        return AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, prompt)
    }

    func code(_ value: String) -> UInt32 {
        value.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    func send(_ suite: String, _ command: String, object: Descriptor? = nil, script: String? = nil,
              data: Descriptor? = nil, wait: Bool = true, interactive: Bool = false) throws -> Descriptor {
        try Task.checkCancellation()
        let event = Descriptor(eventClass: code(suite), eventID: code(command), targetDescriptor: Descriptor(processIdentifier: pid),
                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if let object { event.setParam(object, forKeyword: keyDirectObject) }
        if let script { event.setParam(Descriptor(string: script), forKeyword: code("JvSc")) }
        if let data { event.setParam(data, forKeyword: AEKeyword(keyAEData)) }
        let reply = try event.sendEvent(options: [wait ? .waitForReply : .noReply,
                                                   interactive ? [.alwaysInteract, .canSwitchLayer] : .neverInteract,
                                                   .init(rawValue: UInt(kAEDoNotPromptForUserConsent))],
                                        timeout: timeout)
        if let error = reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value, error != 0 {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(error))
        }
        return reply.paramDescriptor(forKeyword: keyDirectObject) ?? .null()
    }

    private func object(_ type: OSType, form: Int, key: Descriptor, of container: Descriptor) throws -> Descriptor {
        let record = Descriptor.record()
        record.setDescriptor(Descriptor(typeCode: type), forKeyword: AEKeyword(keyAEDesiredClass))
        record.setDescriptor(Descriptor(enumCode: OSType(form)), forKeyword: AEKeyword(keyAEKeyForm))
        record.setDescriptor(key, forKeyword: AEKeyword(keyAEKeyData))
        record.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        guard let specifier = record.coerce(toDescriptorType: typeObjectSpecifier) else { throw CocoaError(.coderInvalidValue) }
        return specifier
    }

    func property(_ key: String, of container: Descriptor = .null()) throws -> Descriptor {
        try object(typeProperty, form: formPropertyID, key: Descriptor(typeCode: code(key)), of: container)
    }

    func get(_ object: Descriptor) throws -> Descriptor {
        try send("core", "getd", object: object)
    }

    func frontWindow() throws -> Descriptor {
        try get(object(code("cwin"), form: formAbsolutePosition, key: Descriptor(int32: 1), of: .null()))
    }
}
