import Foundation

func testUninstallTarget() throws {
    precondition(UninstallTarget.allows("/Applications/Utilities/Foo.app"))
    precondition(UninstallTarget.allows(NSHomeDirectory() + "/Applications/Demo.app"))
    for path in [
        "/Applications/Lumen.app", "/Applications/Safari.app", "/Applications/../Library/Test.app",
        "/Applications/Foo.app/Contents/Helpers/Test.app", "/Applications/./Test.app",
        "/Applications/.Hidden/Test.app", "/Applications//Test.app", "/Applications2/Test.app",
        "/System/Applications/Mail.app", "/Volumes/Drive/Applications/Test.app", "Applications/Test.app"
    ] {
        precondition(!UninstallTarget.allows(path), path)
    }

    let fm = FileManager.default
    let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: directory) }
    let source = URL(fileURLWithPath: CommandLine.arguments[0])
    let app = directory.appendingPathComponent("Polar Fox.app")

    func write(_ url: URL, _ id: String, _ name: String, type: String = "APPL", file: String = "run",
               display: String = "Do Not Suggest") throws {
        let executable = url.appendingPathComponent("Contents/MacOS/run")
        if !fm.fileExists(atPath: executable.path) {
            try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: executable)
        }
        let info = ["CFBundlePackageType": type, "CFBundleIdentifier": id, "CFBundleExecutable": file,
                    "CFBundleName": name, "CFBundleDisplayName": display]
        try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
    }

    let id = "org.example.polar"
    try write(app, id, "PolarFox")
    // Supplying a scan root must never expand the uninstall allowlist.
    precondition((try? UninstallTarget.inspect(app.path, roots: [directory.path])) == nil)
    let plugin = app.appendingPathComponent("Contents/PlugIns/Share.appex")
    try write(plugin, id + ".share", "Share", type: "XPC!")
    try write(app.appendingPathComponent("Contents/PlugIns/Unrelated.appex"), id + "is.share", "Wrong", type: "XPC!")
    try write(app.appendingPathComponent("Contents/PlugIns/Invalid.appex"), id + ".wrong", "Wrong")
    let helpers = app.appendingPathComponent("Contents/Library/LoginItems")
    let helperID = id + ".LaunchHelper"
    try write(helpers.appendingPathComponent("LaunchHelper.app"), helperID, "LaunchHelper")
    try write(helpers.appendingPathComponent("Other.app"), id + "is.helper", "Other")
    try write(helpers.appendingPathComponent("Invalid.app"), id + ".invalid", "Invalid", type: "XPC!")
    let external = app.appendingPathComponent("Contents/Resources/External.app")
    try write(external, id + ".external", "External")
    try fm.createSymbolicLink(at: helpers.appendingPathComponent("Linked.app"), withDestinationURL: external)
    let original = try AppOwnership.verify(app)
    precondition(original.ids == [id, helperID, id + ".share"] && original.names == ["Polar Fox", "PolarFox"])
    let first = original.check(roots: [directory])
    precondition(first.ids == original.ids && first.names == original.names && first.warning == nil)

    let flat = directory.appendingPathComponent("PolarFox.app")
    try fm.createDirectory(at: flat, withIntermediateDirectories: false)
    let byFilename = original.check(roots: [flat])
    precondition(byFilename.names == ["Polar Fox"] && byFilename.ids == original.ids)
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .binary, options: 0)
        .write(to: flat.appendingPathComponent("Info.plist"))
    precondition(original.check(roots: [flat]).ids.isEmpty)
    try fm.createDirectory(at: flat.appendingPathComponent("Contents"), withIntermediateDirectories: false)
    let damaged = original.check(roots: [flat])
    precondition(damaged.ids.isEmpty && damaged.names.isEmpty && damaged.warning != nil)
    try fm.removeItem(at: flat)

    let other = directory.appendingPathComponent("Utilities/Other.app")
    try write(other, "org.example.other", "POLARFOX")
    let shared = other.appendingPathComponent("Contents/PlugIns/Another.appex")
    try write(shared, id + ".share", "Share", type: "XPC!")
    let otherHelpers = other.appendingPathComponent("Contents/Library/LoginItems")
    try fm.createDirectory(at: otherHelpers.appendingPathComponent("Broken.app"), withIntermediateDirectories: true)
    precondition(original.check(roots: [other]).ids == [id, helperID])
    try write(otherHelpers.appendingPathComponent("Helper.app"), helperID.uppercased(), "Helper")
    let collision = original.check(roots: [directory])
    precondition(collision.ids == [id] && collision.names == ["Polar Fox"] && collision.warning != nil)
    try write(other, id.uppercased(), "Another")
    let duplicate = original.check(roots: [directory])
    precondition(duplicate.ids.isEmpty && duplicate.names.isEmpty && duplicate.warning != nil)
    try write(other, "org.example.other", id)
    let masquerade = original.check(roots: [other])
    precondition(masquerade.ids.isEmpty && masquerade.names.isEmpty)
    try write(other, "org.example.other", "Different", display: "POLAR FOX")
    precondition(original.check(roots: [other]).names == ["PolarFox"])
    if getuid() != 0 {
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: otherHelpers.path)
        let blockedHelpers = original.check(roots: [other])
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: otherHelpers.path)
        precondition(blockedHelpers.ids.isEmpty && blockedHelpers.warning != nil)
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: other.path)
        let unreadable = original.check(roots: [other.appendingPathComponent("Contents")])
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: other.path)
        precondition(unreadable.ids.isEmpty && unreadable.names.isEmpty && unreadable.warning != nil)
    }
    try write(app, id, "Shared")
    let renamed = try AppOwnership.verify(app)
    precondition(renamed.names == ["Polar Fox"])
    for bad in ["com.apple.Finder", "LOCAL.LUMEN.LAUNCHER", "unsafe", "org..broken", "org.foo/bar"] {
        try write(app, bad, "PolarFox")
        precondition((try? AppOwnership.verify(app)) == nil)
    }
    try write(app, id, "PolarFox", type: "BNDL")
    precondition((try? AppOwnership.verify(app)) == nil)
    try write(app, id, "PolarFox", file: "../MacOS/run")
    precondition((try? AppOwnership.verify(app)) == nil)
    try write(app, id, "PolarFox")
    let link = directory.appendingPathComponent("Linked.app")
    try fm.createSymbolicLink(at: link, withDestinationURL: app)
    precondition((try? AppOwnership.verify(link)) == nil)
    let executable = app.appendingPathComponent("Contents/MacOS/run")
    try fm.removeItem(at: executable)
    precondition((try? AppOwnership.verify(app)) == nil)
    try fm.createSymbolicLink(at: executable, withDestinationURL: source)
    precondition((try? AppOwnership.verify(app)) == nil)
    try fm.removeItem(at: executable)
    try Data(repeating: 0, count: 64).write(to: executable)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    precondition((try? AppOwnership.verify(app)) == nil)
    try (Data([0xCF, 0xFA, 0xED, 0xFE]) + Data(repeating: 0, count: 60)).write(to: executable)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
    precondition((try? AppOwnership.verify(app)) == nil)
    print("Uninstall path restrictions, package validation and shared data exclusions OK")
}
