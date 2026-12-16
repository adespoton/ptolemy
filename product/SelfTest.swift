// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation

func productSelfTest() throws {
    try check(
        InstallError("Specific recovery instruction").localizedDescription == "Specific recovery instruction",
        "Native alerts must preserve actionable errors")
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("ptolemy-product-test-" + UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    func reject(_ body: () throws -> Void) throws {
        var rejected = false
        do { try body() } catch { rejected = true }
        try check(rejected, "Negative control unexpectedly passed")
    }
    let volume = root.appendingPathComponent("Tiger")
    let medium = root.appendingPathComponent("Tools")
    try fm.createDirectory(
        at: volume.appendingPathComponent("System/Library/CoreServices"), withIntermediateDirectories: true)
    try fm.createDirectory(
        at: volume.appendingPathComponent("System/Installation/Packages"), withIntermediateDirectories: true)
    try fm.createDirectory(at: volume.appendingPathComponent("Library/Preferences"), withIntermediateDirectories: true)
    try plistData(["ProductVersion": "10.4.11", "ProductBuildVersion": "8S165"]).write(
        to: volume.appendingPathComponent("System/Library/CoreServices/SystemVersion.plist"))
    var kernel = Data([0xfe, 0xed, 0xfa, 0xce, 0, 0, 0, 18])
    kernel.append(Data(repeating: 0, count: 24))
    try kernel.write(to: volume.appendingPathComponent("mach_kernel"))
    try check(try validateSystemVolume(volume).version == "10.4.11", "PPC Tiger validation")
    let versions = volume.appendingPathComponent("System/Library/CoreServices/SystemVersion.plist")
    try plistData(["ProductVersion": "10.5.4", "ProductBuildVersion": "9E17"]).write(to: versions)
    try check(try validateSystemVolume(volume).system == "Leopard", "PPC Leopard validation")
    try plistData(["ProductVersion": "10.3.9", "ProductBuildVersion": "7W98"]).write(to: versions)
    try check(try validateSystemVolume(volume).system == "Panther", "PPC Panther validation")
    try plistData(["ProductVersion": "10.6", "ProductBuildVersion": "10A432"]).write(to: versions)
    try reject { _ = try validateSystemVolume(volume) }
    try plistData(["ProductVersion": "10.4.11", "ProductBuildVersion": "8S165"]).write(to: versions)
    try check(
        !ppc32Kernel(Data([0xfe, 0xed, 0xfa, 0xce, 0, 0, 0, 7])) && !ppc32Kernel(Data("random".utf8)),
        "Intel/random negative control")
    kernel[7] = 7
    try kernel.write(to: volume.appendingPathComponent("mach_kernel"))
    try reject { _ = try validateSystemVolume(volume) }
    kernel[7] = 18
    try kernel.write(to: volume.appendingPathComponent("mach_kernel"))
    try fm.createDirectory(at: medium.appendingPathComponent("payload/bin"), withIntermediateDirectories: true)
    let file = Data("our worker".utf8)
    try file.write(to: medium.appendingPathComponent("payload/bin/worker"))
    try Data("print 'fixture'\n".utf8).write(to: medium.appendingPathComponent("install.py"))
    let hash = Insecure.SHA1.hash(data: file).map { String(format: "%02x", $0) }.joined()
    try Data("\(hash) 0755 bin/worker\n".utf8).write(to: medium.appendingPathComponent("manifest.sha1"))
    let prefs = volume.appendingPathComponent("Library/Preferences/loginwindow.plist")
    try plistData(["Preserve": 17]).write(to: prefs)
    let userPrefs = volume.appendingPathComponent("Users/u/Library/Preferences/loginwindow.plist")
    try fm.createDirectory(at: userPrefs.deletingLastPathComponent(), withIntermediateDirectories: true)
    try plistData(["AutoLaunchedApplicationDictionary": [["Hide": "0", "Path": "/Users/u/Applications/Ptolemy Agent.app"]], "Keep": "x"])
        .write(to: userPrefs)
    try ToolsPreinstaller.install(volume: volume, medium: medium)
    try ToolsPreinstaller.install(volume: volume, medium: medium)
    let mine = try plist(Data(contentsOf: userPrefs))
    try check(
        ((mine["AutoLaunchedApplicationDictionary"] as? [[String: Any]])?.first?["Hide"] as? Bool) == false
            && !((mine["AutoLaunchedApplicationDictionary"] as? [[String: Any]])?.first?["Hide"] is String) && mine["Keep"] as? String == "x",
        "A user's login item with Hide as a string (10.2 loginwindow) gets a boolean")
    let value = try plist(Data(contentsOf: prefs))
    try check(
        value["Preserve"] as? Int == 17 && (value["AutoLaunchedApplicationDictionary"] as? [[String: Any]])?.count == 1,
        "Idempotent Tools and preserved preferences")
    /* Silent update: newer Tools of ours replace the installed ones; a folder without our receipt is preserved. */
    let tools = volume.appendingPathComponent("Library/Ptolemy Tools")
    let newer = Data("our newer worker".utf8)
    try newer.write(to: medium.appendingPathComponent("payload/bin/worker"))
    try Data("\(sha1(newer)) 0755 bin/worker\n".utf8).write(to: medium.appendingPathComponent("manifest.sha1"))
    try ToolsPreinstaller.install(volume: volume, medium: medium)
    try check(
        try Data(contentsOf: tools.appendingPathComponent("payload/bin/worker")) == newer
            && (try fm.contentsOfDirectory(atPath: volume.appendingPathComponent("Library").path)).filter {
                $0.hasPrefix(".Ptolemy Tools")
            }.isEmpty, "Silent update: newer Tools replace ours, nothing left beside")
    try fm.removeItem(at: tools.appendingPathComponent(".ptolemy-receipt"))
    try newer.write(to: medium.appendingPathComponent("payload/bin/worker"))
    try Data("\(sha1(file)) 0755 bin/worker\n".utf8).write(to: medium.appendingPathComponent("manifest.sha1"))
    try file.write(to: medium.appendingPathComponent("payload/bin/worker"))
    try reject { try ToolsPreinstaller.install(volume: volume, medium: medium) }  // someone else's folder: preserved
    try check(try Data(contentsOf: tools.appendingPathComponent("payload/bin/worker")) == newer, "Foreign Tools untouched")
    try Data("tampered".utf8).write(to: medium.appendingPathComponent("payload/bin/worker"))
    try reject { try ToolsPreinstaller.install(volume: volume, medium: medium) }
    try reject { _ = try checkedChild(root, "../outside") }
    try reject { _ = try checkedChild(root, "/absolute") }
    let identity = InstallerIdentity(version: "10.4", build: "8A428")
    let installer = root.appendingPathComponent("installer.iso")
    var item = Installation(installer: installer.path, installerIdentity: identity)
    try check(item.shownIdentity.version == "10.4", "The window names the installer until the system is read")
    item.systemIdentity = InstallerIdentity(version: "10.4.11", build: "8S165")
    try check(item.shownIdentity.build == "8S165", "The window names the installed system once read")
    let legacy = try JSONDecoder().decode(
        Installation.self,
        from: Data(
            #"{"schema":1,"id":"\#(UUID().uuidString)","name":"Tiger","cpu":"7447a","ram":2048,"diskGiB":40,"phase":"ready","installer":"/x.iso","installerIdentity":{"version":"10.4","build":"8A428"}}"#
                .utf8))
    try check(legacy.systemIdentity == nil && legacy.shownIdentity.build == "8A428", "installation.json without systemIdentity")
    try check(legacy.toolsDigest == nil, "installation.json without toolsDigest: Tools are put on the disk at the next start")
    item.systemIdentity = nil
    let machine = root.appendingPathComponent("u1"), disk = machine.appendingPathComponent("Tiger.sparsebundle")
    try fm.createDirectory(at: disk, withIntermediateDirectories: true)
    try plistData(["bundle-backingstore-version": 1]).write(to: disk.appendingPathComponent("Info.plist"))
    try check(!(try ensureBundleV1(disk) { _, _ in throw InstallError("hdiutil must not run for a version-1 disk") }), "U1: v1 untouched")
    try plistData(["bundle-backingstore-version": 2]).write(to: disk.appendingPathComponent("Info.plist"))
    try check(
        try ensureBundleV1(disk) { _, args in
            let out = URL(fileURLWithPath: args.last!)
            try fm.createDirectory(at: out, withIntermediateDirectories: false)
            try plistData(["bundle-backingstore-version": 1]).write(to: out.appendingPathComponent("Info.plist"))
            return Data()
        }, "U1: v2 converted")
    try check(
        (try plist(Data(contentsOf: disk.appendingPathComponent("Info.plist"))))["bundle-backingstore-version"] as? Int == 1
            && fm.fileExists(atPath: machine.appendingPathComponent("Tiger-v2.sparsebundle").path), "U1: v1 in place, v2 kept")
    /* resetClassicDisplays: Mac OS 9's "Display Preferences" goes; a disk without one is fine. */
    let os9Prefs = root.appendingPathComponent("os9prefs/System Folder/Preferences")
    try fm.createDirectory(at: os9Prefs, withIntermediateDirectories: true)
    try Data([1, 2, 3]).write(to: os9Prefs.appendingPathComponent("Display Preferences"))
    try resetClassicDisplays(root.appendingPathComponent("os9prefs"))
    try resetClassicDisplays(root.appendingPathComponent("os9prefs"))
    try check(!fm.fileExists(atPath: os9Prefs.appendingPathComponent("Display Preferences").path), "Mac OS 9's Display Preferences reset")
    /* nativeJournal: a disk with a little-endian, empty journal (as this Mac leaves it) gets the PowerPC order back once. */
    let jd = root.appendingPathComponent("jnl.sparsebundle")
    try fm.createDirectory(at: jd.appendingPathComponent("bands"), withIntermediateDirectories: true)
    try plistData(["band-size": 65536, "bundle-backingstore-version": 1]).write(to: jd.appendingPathComponent("Info.plist"))
    var img = [UInt8](repeating: 0, count: 65536)
    func put(_ at: Int, _ bytes: [UInt8]) { img.replaceSubrange(at..<at + bytes.count, with: bytes) }
    func be32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 0xff), UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)] }
    put(0, [0x45, 0x52, 2, 0])  // "ER", 512-byte blocks
    put(512, [0x50, 0x4d, 0, 0] + be32(1) + be32(8) + be32(64))  // "PM", one entry, slice at block 8
    put(512 + 48, Array("Apple_HFS".utf8))
    put(4096 + 1024, [0x48, 0x2b, 0, 4] + be32(1 << 13) + Array("10.0".utf8) + be32(1))  // H+, journaled, JIB in block 1
    put(4096 + 1024 + 40, be32(4096))
    put(4096 + 4096, be32(1) + [UInt8](repeating: 0, count: 32) + be32(0) + be32(8192))  // in the volume, journal at 8192
    let le: [UInt8] = [0x78, 0x4c, 0x4e, 0x4a, 0x78, 0x56, 0x34, 0x12] + [0, 0x7c, 0x0b, 0, 0, 0, 0, 0] + [0, 0x7c, 0x0b, 0, 0, 0, 0, 0]
    put(4096 + 8192, le + [0, 0, 0x80, 0, 0, 0, 0, 0] + [0, 0x10, 0, 0] + [1, 2, 3, 4] + [0, 2, 0, 0])
    try Data(img).write(to: jd.appendingPathComponent("bands/0"))
    try check(try nativeJournal(jd), "nativeJournal: a little-endian journal header rewritten")
    let fixed = [UInt8](try Data(contentsOf: jd.appendingPathComponent("bands/0")))[(4096 + 8192)..<(4096 + 8192 + 48)]
    try check(fixed.prefix(32).elementsEqual([0x4a, 0x4e, 0x4c, 0x78, 0x12, 0x34, 0x56, 0x78, 0, 0, 0, 0, 0, 0x0b, 0x7c, 0, 0, 0, 0, 0, 0, 0x0b, 0x7c, 0, 0, 0, 0, 0, 0, 0x80, 0, 0]),
              "nativeJournal: magic, endian, start, end and size big-endian")
    try check(!(try nativeJournal(jd)), "nativeJournal: a big-endian header untouched")
    var commands = [(String, [String])]()
    var failResize = false
    let library = try ProductLibrary(root: root.appendingPathComponent("Library")) { tool, args in
        commands.append((tool, args))
        if args.first == "create" {
            try fm.createDirectory(at: URL(fileURLWithPath: args.last!), withIntermediateDirectories: false)
        }
        if tool == "/bin/cp" { try fm.copyItem(at: URL(fileURLWithPath: args[2]), to: URL(fileURLWithPath: args[3])) }
        if args.first == "resize" && failResize { throw InstallError("Injected resize failure") }
        return try plistData(["images": []])
    }
    let folder = try library.create(item)
    try check(try library.list() == [folder], "Library publication")  // URL equality, as the window selects it
    let elsewhere = root.appendingPathComponent("other").appendingPathComponent(folder.lastPathComponent)
    let packageList = try library.list()
    try check(ProductLibrary.packageIndex(URL(fileURLWithPath: folder.path, isDirectory: false), in: packageList) == 0
        && ProductLibrary.packageIndex(elsewhere, in: packageList) == nil
        && ProductLibrary.packageIndex(folder.appendingPathComponent("Tiger.sparsebundle"), in: packageList) == nil
        && ProductLibrary.packageIndex(URL(string: "https://example.invalid/test.ptolemy")!, in: packageList) == nil,
        "Finder selects only a package in the current library")
    let recipe = commands[0].1
    try check(
        recipe.contains("SPARSEBUNDLE") && recipe.contains("HFS+J") && recipe.contains("SPUD"), "Sparse HFS/APM recipe")
    do {
        let lease = try ProductLock(folder)
        try reject { _ = try ProductLock(folder) }
        withExtendedLifetime(lease) {}
    }
    failResize = true
    try reject { try library.resize(folder, to: 80) }
    try check(try Installation.load(folder).diskGiB == 40, "Failed resize preserved configuration")
    failResize = false
    try library.resize(folder, to: 80)
    try check(try Installation.load(folder).diskGiB == 80, "Atomic resize publication")
    try library.resize(folder, to: 100)
    let backups = try fm.contentsOfDirectory(at: library.root, includingPropertiesForKeys: nil).filter {
        $0.pathExtension == "ptolemy-backup"
    }
    try check(
        backups.count == 1 && (try Installation.load(backups[0])).diskGiB == 80,
        "One resize backup per machine, the latest")
    try reject { try library.resize(folder, to: 20) }
    /* File > Duplicate (b6-c309): a clone under a new id and name, without the session logs; not while in use */
    try Data("log".utf8).write(to: folder.appendingPathComponent("session.log"))
    let twin = try library.duplicate(folder)
    let original = try Installation.load(folder), copied = try Installation.load(twin), listed = try library.list()
    try check(
        twin != folder && copied.id != original.id && copied.name == original.name + PT(" Copy")
            && copied.diskGiB == original.diskGiB && twin.lastPathComponent == copied.id.uuidString + ".ptolemy"
            && !fm.fileExists(atPath: twin.appendingPathComponent("session.log").path) && listed.count == 2,
        "Duplicate: a clone under a new id and name, without the session logs")
    do {
        let lease = try ProductLock(folder)
        try reject { _ = try library.duplicate(folder) }
        withExtendedLifetime(lease) {}
    }
    try fm.removeItem(at: twin)
    try fm.removeItem(at: folder.appendingPathComponent("session.log"))
    item.ram = 513
    try reject { try item.validate() }
    item.ram = 2048
    item.cpu = "G5"
    try reject { try item.validate() }
    item.cpu = "7447a-dual"
    try reject { try item.validate() }  // Tiger: no Dual G4
    var leopard = item
    leopard.installerIdentity = InstallerIdentity(version: "10.5", build: "9A581")
    try leopard.validate()
    try check(
        !cpuChoices(item).contains { $0.id == "7447a-dual" } && cpuChoices(leopard).contains { $0.id == "7447a-dual" },
        "Dual G4 is offered under Leopard only")
    try check(!cpuChoices(leopard).contains { $0.id == "750" } && cpuChoices(item).contains { $0.id == "750" }, "G3: not under Leopard")
    try check(gpuChoices(leopard).map { $0.id } == ["9700"], "Leopard: the Radeon 9700 alone")
    let resources = ProductResources(root: root)
    item.cpu = "7447a"
    let a = resources.arguments(item, folder, cd: "/dev/rdisk20")
    /* Mac OS 9 and Panther (beta 6): the CD image read raw, the processors, the engine's arguments, a blank disk, Energy
     * Saver set aside. The fixture: an Apple partition map whose entry 1 is an HFS partition at block 8, its MDB "BD". */
    var cd = Data(count: 512 * 24)
    cd[0] = 0x45
    cd[1] = 0x52
    cd[512] = 0x50
    cd[513] = 0x4d
    cd[512 + 11] = 8
    for (i, c) in "Apple_HFS".utf8.enumerated() { cd[512 + 48 + i] = c }
    let mdb = 8 * 512 + 1024
    cd[mdb] = 0x42
    cd[mdb + 1] = 0x44
    cd[mdb + 36] = 4
    for (i, c) in "Mac9".utf8.enumerated() { cd[mdb + 37 + i] = c }
    cd[mdb + 95] = 16  // drFndrInfo[0]: the blessed System Folder
    let cdURL = root.appendingPathComponent("os9.iso")
    try cd.write(to: cdURL)
    let os9 = try os9Installer(cdURL)
    // A disc image cut short (owner 15.12, a Puma image 62 MB short): its partition map's HFS Plus volume, 2 MiB, past the end
    var apm = [UInt8](repeating: 0, count: 4096 + 2048)
    apm[0] = 0x45; apm[1] = 0x52
    for (i, (start, blocks, type)) in [(1, 7, "Apple_partition_map"), (8, 4096, "Apple_HFS")].enumerated() {
        let e = 512 * (i + 1)
        apm[e] = 0x50; apm[e + 1] = 0x4d; apm[e + 7] = 2
        for k in 0..<4 { apm[e + 8 + k] = UInt8(start >> (24 - 8 * k) & 255); apm[e + 12 + k] = UInt8(blocks >> (24 - 8 * k) & 255) }
        for (k, c) in type.utf8.enumerated() { apm[e + 48 + k] = c }
    }
    apm[4096 + 1024] = 0x48; apm[4096 + 1025] = 0x2b; apm[4096 + 1024 + 42] = 0x10; apm[4096 + 1024 + 46] = 0x02  // 4096 x 512
    let cut = root.appendingPathComponent("cut.iso")
    try Data(apm).write(to: cut)
    try reject { try discImageComplete(cut) }
    let grow = try FileHandle(forWritingTo: cut)
    try grow.truncate(atOffset: UInt64(4096 + 2 << 20))
    try grow.close()
    try discImageComplete(cut)
    try discImageComplete(cdURL)
    // A CD whose HFS volume claims more than was pressed (Zork Nemesis's: 75 MB of free blocks past the disc's end)
    var disc = [UInt8](repeating: 0, count: 4096)
    disc[1024] = 0x42; disc[1025] = 0x44  // "BD", its bitmap at sector 3, 1000 blocks of 512 bytes from sector 4
    disc[1024 + 15] = 3; disc[1024 + 18] = 0x03; disc[1024 + 19] = 0xe8; disc[1024 + 22] = 0x02; disc[1024 + 29] = 4
    disc[1536] = 0xf0  // blocks 0-3 in use: the data ends at 4096, the file's end
    let pressed = root.appendingPathComponent("pressed.iso")
    try Data(disc).write(to: pressed)
    try discImageComplete(pressed)
    disc[1536 + 124] = 0x01  // block 999 in use: past the file's end
    try Data(disc).write(to: pressed)
    try reject { try discImageComplete(pressed) }
    try FileManager.default.removeItem(at: pressed)
    try FileManager.default.removeItem(at: cut)
    try check(os9.classic && os9.system == "Mac OS 9" && os9.build == "Mac9" && !os9.tools, "Mac OS 9 CD read raw")
    try check(maxDiskGiB(os9) == 128 && maxDiskGiB(InstallerIdentity(version: "10.4", build: "8A428")) == 2047,
              "Disk limit: Mac OS 9 128 GiB (28-bit ATA), Mac OS X 2047 GiB")
    var unblessed = cd
    unblessed[mdb + 95] = 0
    try unblessed.write(to: root.appendingPathComponent("plain.iso"))
    try reject { _ = try os9Installer(root.appendingPathComponent("plain.iso")) }
    var wrapper = cd  // Jaguar's and Panther's CDs: an HFS wrapper ("BD", blessed) around HFS Plus ("H+" at 124)
    wrapper[mdb + 124] = 0x48
    wrapper[mdb + 125] = 0x2b
    try wrapper.write(to: root.appendingPathComponent("wrapper.iso"))
    try reject { _ = try os9Installer(root.appendingPathComponent("wrapper.iso")) }
    try check(InstallerIdentity(version: "10.2.8", build: "6R73").system == "Jaguar", "Jaguar by its version")
    try check(
        InstallerIdentity(version: "10.1", build: "5G64").system == "Puma" && InstallerIdentity(version: "10.0.3", build: "4P13").early
            && !InstallerIdentity(version: "10.2", build: "6C115").early, "Mac OS X 10.0 and 10.1 by their versions")
    /* The Mac OS 9 disk's first band from two stand-in drivers: block 0 lists both, the map has four entries, the second
     * driver's byte 24 is 0x44, each entry carries its code's size, checksum and marker. */
    try check(os9Checksum([1, 2, 3]) == 0x16, "Drive Setup's checksum: add, then rotate left")
    let (band, hfs) = try os9FirstBand(first: Data(repeating: 7, count: 700), second: Data(repeating: 9, count: 1500), blocks: 16_777_216)
    let fb = [UInt8](band)
    func be32(_ o: Int) -> Int { Int(fb[o]) << 24 | Int(fb[o + 1]) << 16 | Int(fb[o + 2]) << 8 | Int(fb[o + 3]) }
    try check(
        hfs == 4 && fb[0] == 0x45 && fb[17] == 2 && be32(18) == 64 && fb[24] == 7 && fb[25] == 1 && fb[32] == 0xf8
            && be32(512 + 4) == 4 && String(decoding: fb[2048 + 48..<2048 + 57], as: UTF8.self) == "Apple_HFS"
            && be32(1024 + 96) == 1024 && be32(1024 + 116) == Int(os9Checksum([UInt8](repeating: 7, count: 700) + [UInt8](repeating: 0, count: 324)))
            && fb[1024 + 136] == 0x70 && fb[1536 + 136] == 0x77 && fb[64 * 512] == 7 && fb[118 * 512 + 24] == 0x44
            && fb[118 * 512 + 23] == 9 && be32(2048 + 8) == 118 + 74 && be32(2048 + 12) == 16_777_216 - 192,
        "Mac OS 9 disk: driver list, map, drivers")
    let start = Data(repeating: 9, count: 16568)
    let stubFork = resourceFork([(kind: "vers", id: 1, attributes: 0, data: Data([1, 2])), (kind: "boot", id: 2, attributes: 0x50, data: start)])
    let parsed = try os9Resources([UInt8](stubFork), "fork")
    try check(
        parsed.count == 2 && parsed[1].kind == "boot" && parsed[1].id == 2 && parsed[1].attributes == 0x50 && parsed[1].data == start,
        "Resource fork written and read back")
    let fortyGiB = 83_886_080, wrapped = os9Wrapper(sectors: fortyGiB, system: stubFork, name: "Macintosh HD", now: 0xe000_0000)
    func bigEndian(_ d: Data, _ o: Int, _ n: Int) -> Int { (0..<n).reduce(0) { $0 << 8 | Int(d[d.startIndex + o + $1]) } }
    let wrapperMDB = wrapped.writes.first { $0.0 == 1024 }?.1 ?? Data()
    try check(
        wrapperMDB.count == 512 && bigEndian(wrapperMDB, 0, 2) == 0x4244 && bigEndian(wrapperMDB, 124, 2) == 0x482b && wrapped.embed % 4096 == 0
            && wrapped.embed == bigEndian(wrapperMDB, 28, 2) * 512 + bigEndian(wrapperMDB, 126, 2) * bigEndian(wrapperMDB, 20, 4)
            && wrapped.length == bigEndian(wrapperMDB, 128, 2) * bigEndian(wrapperMDB, 20, 4) && bigEndian(wrapperMDB, 18, 2) <= 65535
            && wrapped.embed + wrapped.length <= (fortyGiB - 2) * 512
            && wrapped.writes.contains { $0.0 == (fortyGiB - 2) * 512 && $0.1 == wrapperMDB }
            && wrapped.writes.allSatisfy { $0.0 % 512 == 0 && $0.1.count % 512 == 0 },
        "Mac OS 9 disk: an HFS wrapper around the HFS Plus volume, its System in it")
    var nine = Installation(installer: cdURL.path, installerIdentity: os9)
    try check(nine.card == "9000", "Mac OS 9: the Radeon 9000 alone by default (owner 10.12)")
    nine.cpu = "7455"
    try check(ramChoices(os9) == [512, 768, 1024, 1280, 1536] && ramChoices(nil).last == 2048 && ramChoices(nil).count == 7, "Memory menu: real sizes")
    nine.ram = 2048  // more than Mac OS 9 can use: it starts with 1.5 GB
    try check(resources.arguments(nine, folder, cd: nil).joined(separator: " ").contains("--ram-mb 1536 ")
        && resources.arguments(item, folder, cd: nil).joined(separator: " ").contains("--ram-mb \(item.ram) "), "Mac OS 9 memory limit")
    nine.ram = 512
    try nine.validate()
    try check(cpuChoices(nine).map { $0.id } == ["750", "7400", "7455"] && !nine.diskArguments.contains("-fs"), "Mac OS 9: G3, 7400, 7455; blank disk")
    let fromCD = resources.arguments(nine, folder, cd: cdURL.path)
    for args in [fromCD, resources.arguments(nine, folder, cd: nil)] {
        try check(args.contains("--network-gmac") && args.contains("--network-user"), "Mac OS 9: GMAC on the user network")
        try check(!args.contains("--pointer-as-mouse"), "Mac OS 9: keep the native pointer")
    }
    try check(
        fromCD.contains("boot-command=" + os9Compatible + "boot") && fromCD.contains("--boot-cd")
            && fromCD.firstIndex(of: "--radeon-id").map { fromCD[$0 + 1] == "4966" } == true && !fromCD.contains("--voodoo5")
            && !fromCD.contains("--voodoo") && resources.environment(.installer, nine)["PT_DISPLAY_NDRV"] == "classic",
        "Mac OS 9 from its CD on the Radeon 9000 alone: its Mac OS 9 display driver")
    try check(resources.environment(.installer, nine)["PT_CD_SPEED"] == "52" && resources.environment(.ready, nine)["PT_CD_SPEED"] == nil,
        "Mac OS 9's installer reads its CD at a 52x drive's pace, the installed system at once")
    var nineV5 = nine
    nineV5.gpu = "v5500"
    try nineV5.validate()
    for args in [resources.arguments(nineV5, folder, cd: cdURL.path), resources.arguments(nineV5, folder, cd: nil)] {
        try check(args.firstIndex(of: "--voodoo5").map { args[$0 + 1] } == resources.v5Driver.path
            && !args.contains("--radeon-id") && resources.environment(.ready, nineV5)["PT_DISPLAY_NDRV"] == nil,
            "Mac OS 9 on the Voodoo 5 when chosen, on both boot paths")
    }
    var nineBoth = nine
    nineBoth.gpu = "9000+v5500"
    try nineBoth.validate()
    for args in [resources.arguments(nineBoth, folder, cd: cdURL.path), resources.arguments(nineBoth, folder, cd: nil)] {
        try check(args.firstIndex(of: "--voodoo5").map { args[$0 + 1] } == resources.v5Driver.path && args.contains("--voodoo5-second")
            && args.firstIndex(of: "--radeon-id").map { args[$0 + 1] == "4966" } == true
            && resources.environment(.ready, nineBoth)["PT_DISPLAY_NDRV"] == "classic",
            "Mac OS 9 on both cards when chosen: the Radeon 9000 with its display driver, the Voodoo 5 beside it")
    }
    try check(!fromCD.contains("--voodoo5-second") && !resources.arguments(nineV5, folder, cd: nil).contains("--voodoo5-second"),
        "Mac OS 9 on one card: no second card")
    for args in [fromCD, resources.arguments(nine, folder, cd: nil)] {
        try check(args.firstIndex(of: "--rom").map { args[$0 + 1] } == resources.v5Firmware.path,
            "Mac OS 9 boots its board firmware on both boot paths")
    }
    try check(!resources.arguments(item, folder, cd: nil).contains("--voodoo5")
        && resources.arguments(item, folder, cd: nil).contains(resources.rom.path), "OS X keeps its firmware")
    nine.bootPartition = 9
    try check(
        resources.arguments(nine, folder, cd: nil).contains("boot-command=" + os9Compatible + "boot hd:9,\\\\:tbxi"),
        "Mac OS 9 from the disk's partition 9")
    try check(resources.environment(.installer, nine)["PT_EDID_MODE"] == "screen/1.5", "Mac OS 9: the screen's size over 1.5")
    try check(resources.environment(.ready, nine)["PT_CAMERA"] == "0", "Mac OS 9: no USB camera (no driver for it)")
    try check(resources.environment(.ready, nine)["PT_SCREEN_AT"] == nil, "Mac OS 9: the screen where the firmware puts it")
    let nineVolume = root.appendingPathComponent("os9-volume"), classic = root.appendingPathComponent("tools-classic.rsrc")
    try fm.createDirectory(at: nineVolume.appendingPathComponent("System Folder/Extensions"), withIntermediateDirectories: true)
    try Data(repeating: 7, count: 64).write(to: classic)
    try installToolsClassic(nineVolume, classic)
    let extensionFile = nineVolume.appendingPathComponent("System Folder/Extensions/Ptolemy Tools")
    var finderInfo = [UInt8](repeating: 0, count: 32)
    try check(
        (try? Data(contentsOf: extensionFile.appendingPathComponent("..namedfork/rsrc"))) == Data(repeating: 7, count: 64)
            && getxattr(extensionFile.path, "com.apple.FinderInfo", &finderInfo, 32, 0, 0) == 32
            && Array(finderInfo[0..<10]) == Array("INITptol".utf8) + [4, 0],
        "Mac OS 9: Tools Classic in Extensions (resources, INIT ptol, custom icon)")
    var dockHeader = [UInt8](repeating: 0, count: 128)  // MacBinary: name, type and creator, 5 bytes of data, 3 of resources
    dockHeader[1] = 11
    dockHeader.replaceSubrange(2..<13, with: Array("PtolemyDock".utf8))
    dockHeader.replaceSubrange(65..<73, with: Array("APPLPtDk".utf8))
    dockHeader[73] = 1  // hasBeenInited: the Finder's to set
    dockHeader[86] = 5
    dockHeader[90] = 3
    let dockBin = root.appendingPathComponent("dock.bin")
    try Data(dockHeader + Array("Joy!p".utf8) + [UInt8](repeating: 0, count: 123) + [1, 2, 3] + [UInt8](repeating: 0, count: 125))
        .write(to: dockBin)
    try fm.createDirectory(at: nineVolume.appendingPathComponent("System Folder/Startup Items"), withIntermediateDirectories: true)
    try installClassicDock(nineVolume, dockBin)
    let dockFile = nineVolume.appendingPathComponent("System Folder/Startup Items/Ptolemy Dock")
    try check(
        (try? Data(contentsOf: dockFile)) == Data("Joy!p".utf8)
            && (try? Data(contentsOf: dockFile.appendingPathComponent("..namedfork/rsrc"))) == Data([1, 2, 3])
            && getxattr(dockFile.path, "com.apple.FinderInfo", &finderInfo, 32, 0, 0) == 32
            && Array(finderInfo[0..<10]) == Array("APPLPtDk".utf8) + [0x20, 0],
        "Mac OS 9: Ptolemy Dock in Startup Items (both forks, APPL PtDk, hasBundle)")
    try Data("mine".utf8).write(to: dockFile)
    try installClassicDock(nineVolume, dockBin)
    try check((try? Data(contentsOf: dockFile)) == Data("mine".utf8), "Mac OS 9: a Dock in Startup Items is kept")
    let atiArchive = root.appendingPathComponent("ati.plist"), atiExtensions = nineVolume.appendingPathComponent("System Folder/Extensions")
    func atiFile(_ version: [UInt8]) -> ClassicDriver {  // 'vers' 1: major, minor and bug fix, stage (final), release
        ClassicDriver(data: Data([1]), resource: resourceFork([("vers", 1, 0, Data(version + [0x80, 0, 0, 0]))]),
                      finder: Data(Array("INITATI ".utf8) + [UInt8](repeating: 0, count: 24)))
    }
    let ours = atiFile([5, 0x65])
    try PropertyListEncoder().encode(Dictionary(uniqueKeysWithValues: classicATINames.map { ($0, ours) })).write(to: atiArchive)
    func atiOurs() -> Bool {
        classicATINames.allSatisfy { (try? Data(contentsOf: atiExtensions.appendingPathComponent($0 + "/..namedfork/rsrc"))) == ours.resource }
    }
    try installClassicATI(nineVolume, atiArchive)
    try check(atiOurs() && classicVersion(ours.resource) == 0x0565_8000, "Mac OS 9: ATI's drivers in Extensions")
    try writeClassicFile(atiFile([5, 0x52]), "ATI Graphics Accelerator", atiExtensions)  // a 9.2.2 CD's (Chinese)
    try installClassicATI(nineVolume, atiArchive)
    try check(atiOurs(), "Mac OS 9: an older ATI set (a 9.2.2 CD's) is replaced")
    try writeClassicFile(atiFile([5, 0x69]), "ATI Graphics Accelerator", atiExtensions)  // GitHub #45's
    try fm.removeItem(at: atiExtensions.appendingPathComponent("ATI Video Accelerator"))
    try installClassicATI(nineVolume, atiArchive)
    try check(!fm.fileExists(atPath: atiExtensions.appendingPathComponent("ATI Video Accelerator").path),
        "Mac OS 9: a newer ATI set of the system's own is kept")
    let atiOff = nineVolume.appendingPathComponent("System Folder/Extensions (Disabled)")
    for name in classicATINames { try? fm.removeItem(at: atiExtensions.appendingPathComponent(name)) }
    try fm.createDirectory(at: atiOff, withIntermediateDirectories: true)
    try Data("mine".utf8).write(to: atiOff.appendingPathComponent("ATI Radeon 3D Accelerator"))
    try installClassicATI(nineVolume, atiArchive)
    try check(!fm.fileExists(atPath: atiExtensions.appendingPathComponent("ATI Graphics Accelerator").path),
        "Mac OS 9: ATI files turned off in Extensions Manager keep the set out")
    do {  // Mac OS 9 in Japanese (b6-c414): the System Folder by its System's kind, Extensions and Control Panels by its 'fld#'
        let vol = root.appendingPathComponent("os9-jp"), sys = vol.appendingPathComponent("システムフォルダ")
        try fm.createDirectory(at: sys.appendingPathComponent("コントロールパネル"), withIntermediateDirectories: true)
        try fm.createDirectory(at: sys.appendingPathComponent("機能拡張"), withIntermediateDirectories: true)
        func entry(_ kind: String, _ name: String) -> [UInt8] {
            let b = [UInt8](name.data(using: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(1)))!)
            return Array(kind.utf8) + [0, 0, 0, UInt8(b.count)] + b + (b.count & 1 == 1 ? [0] : [])
        }
        func kind(_ file: URL, _ k: String) throws {
            let info = Array(k.utf8) + [UInt8](repeating: 0, count: 24)
            try check(setxattr(file.path, "com.apple.FinderInfo", info, 32, 0, 0) == 0, "Finder info for " + k)
        }
        let system = sys.appendingPathComponent("System"), saver = sys.appendingPathComponent("コントロールパネル/省エネルギー設定")
        try Data().write(to: system)
        func descriptor(_ kind: String, _ name: String) -> [UInt8] {  // 'nfd#' alone names Startup Items and the (Disabled) folders
            let b = [UInt8](name.data(using: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(1)))!)
            var d: [UInt8] = [0, 0, 0, 0] + Array(kind.utf8)
            d += [0, 0, 0, 0xa8] + Array("relfmacsicon".utf8)
            d += Array(kind.utf8) + [0, 0, 0, 0, UInt8(b.count)] + b
            return d + (b.count & 1 == 0 ? [0] : [])
        }
        try resourceFork([("itlc", 0, 0, Data([0, 1, 0, 0])), ("fld#", 0, 0, Data(entry("extn", "機能拡張") + entry("ctrl", "コントロールパネル"))),
            ("nfd#", 0, 0, Data([0, 2] + descriptor("strt", "起動項目") + descriptor("ctrD", "コントロールパネル（使用停止）")))])
            .write(to: system.appendingPathComponent("..namedfork/rsrc"))
        try kind(system, "zsysMACS")
        try Data().write(to: saver)
        try kind(saver, "APPCwnkl")
        try installToolsClassic(vol, classic)
        try installClassicDock(vol, dockBin)
        try disableEnergySaver(vol)
        try check(
            fm.fileExists(atPath: sys.appendingPathComponent("機能拡張/Ptolemy Tools").path)
                && fm.fileExists(atPath: sys.appendingPathComponent("起動項目/Ptolemy Dock").path)
                && fm.fileExists(atPath: sys.appendingPathComponent("コントロールパネル（使用停止）/省エネルギー設定").path)
                && ClassicFolders(vol).preferences.lastPathComponent == "Preferences",
            "Mac OS 9 in Japanese: Tools Classic in 機能拡張, the Dock in 起動項目, Energy Saver in コントロールパネル（使用停止）")
    }
    nine.cpu = "7447a"
    try reject { try nine.validate() }
    var panther = item
    panther.installerIdentity = InstallerIdentity(version: "10.3.9", build: "7W98")
    panther.cpu = "7400"
    try panther.validate()
    try check(
        panther.installerIdentity.tools && resources.medium(panther.installerIdentity) == resources.legacyTools
            && resources.medium(item.installerIdentity) == resources.tools
            && resources.arguments(panther, folder, cd: nil).contains("--vram-mb"), "Panther: 7400, 128 MB of VRAM, legacy Tools")
    /* Video memory (owner 10.12): Tiger 128 by default, as in beta 4; Tiger and Leopard choose 128 or 256; no one else. */
    func vramArg(_ i: Installation) -> String? {
        let a = resources.arguments(i, folder, cd: nil)
        return a.firstIndex(of: "--vram-mb") == a.lastIndex(of: "--vram-mb") ? a.lastIndex(of: "--vram-mb").map { a[$0 + 1] } : "twice"
    }
    var leopardVram = item
    leopardVram.installerIdentity = InstallerIdentity(version: "10.5.8", build: "9L31a")
    try leopardVram.validate()
    var tiger256 = item
    tiger256.vram = 256
    try tiger256.validate()
    var leopard128 = leopardVram
    leopard128.vram = 128
    try leopard128.validate()
    try check(
        vramArg(item) == "128" && vramArg(tiger256) == "256" && vramArg(leopardVram) == "256" && vramArg(leopard128) == "128"
            && vramArg(panther) == "128" && vramChoices(panther).isEmpty, "Video memory: Tiger 128 / Leopard 256 by default, 128 or 256 chosen")
    var tigerOdd = item
    tigerOdd.vram = 512
    try reject { try tigerOdd.validate() }
    var pantherChosen = panther
    pantherChosen.vram = 256
    try reject { try pantherChosen.validate() }
    panther.cpu = "7447a"
    try reject { try panther.validate() }
    var jaguar = panther
    jaguar.installerIdentity = InstallerIdentity(version: "10.2.8", build: "6R73")
    jaguar.cpu = "7447a"
    try jaguar.validate()
    try check(cpuChoices(panther).map { $0.id } == ["750", "7400", "7455"], "Panther: G3, 7400, 7455")
    jaguar.cpu = "7400"
    let ja = resources.arguments(jaguar, folder, cd: nil)
    try check(ja.contains("--pointer-as-mouse") && ja.contains("--network-gmac") && !ja.contains("--voodoo"), "Jaguar: mouse, GMAC")
    try check(ja.firstIndex(of: "--radeon-id").map { ja[$0 + 1] == "4966" } == true, "Jaguar: the Radeon 9000")
    var puma = jaguar
    puma.installerIdentity = InstallerIdentity(version: "10.1", build: "5G64")
    try check(cpuChoices(puma).map { $0.id } == ["7400", "750"], "10.1: 7400, G3")
    try puma.validate()
    puma.cpu = "7447a"
    try reject { try puma.validate() }
    puma.cpu = "7400"
    let pa = resources.arguments(puma, folder, cd: nil)
    try check(
        pa.contains("--pointer-as-mouse") && pa.contains("--network-gmac")
            && pa.firstIndex(of: "--radeon-id").map { pa[$0 + 1] == "5157" } == true
            && pa.lastIndex(of: "--vram-mb").map { pa[$0 + 1] == "64" } == true && puma.card == "7500"
            && (try? resources.toolsDigest(puma.installerIdentity)) == nil
            && resources.environment(.installer, puma)["PT_EDID_MODE"] == "1024x768", "10.1: mouse, GMAC, the 9700, no Tools, the installer at 1024 x 768")
    /* graphics cards: Tiger and Panther choose, the 9700 by default; Jaguar and Mac OS 9 the 9000, Leopard the 9700 */
    try check(
        gpuChoices(item).map { $0.id } == ["9700"] && gpuChoices(item, all: true).map { $0.id } == ["9700", "9000"]
            && item.card == "9700" && !resources.arguments(item, folder, cd: nil).contains("--radeon-id"),
        "Tiger: the Radeon 9700; the 9000 for troubleshooting")
    var nineThousand = item
    nineThousand.gpu = "9000"
    try nineThousand.validate()
    let nt = resources.arguments(nineThousand, folder, cd: nil)
    try check(nt.firstIndex(of: "--radeon-id").map { nt[$0 + 1] == "4966" } == true, "Tiger: the Radeon 9000 when chosen")
    nineThousand.gpu = "G400"
    try reject { try nineThousand.validate() }
    try check(
        gpuChoices(jaguar, all: true).map { $0.id } == ["9000"]
            && gpuChoices(nine).map { $0.id } == ["9000", "9000+v5500", "v5500"]
            && gpuChoices(nine, all: true).map { $0.id } == ["9000", "9000+v5500", "v5500"],
        "Jaguar: 9000; Mac OS 9: all three cards to choose, the Radeon 9000 first")
    do {  // Mac OS 9 keeps its own OpenGL: the dev builds' 1.2.1 goes, the disk's own comes back from Extensions (Disabled)
        let vol = root.appendingPathComponent("os9-gl"), sys = vol.appendingPathComponent("System Folder")
        let ext = sys.appendingPathComponent("Extensions"), kept = sys.appendingPathComponent("Extensions (Disabled)")
        try fm.createDirectory(at: ext, withIntermediateDirectories: true)
        try fm.createDirectory(at: kept, withIntermediateDirectories: true)
        var known = Set<String>()
        for name in classicOpenGLNames {
            let old = Data(("1.2.1 " + name).utf8)
            known.insert(SHA256.hash(data: old).map { String(format: "%02x", $0) }.joined())
            try old.write(to: ext.appendingPathComponent(name))
            try Data(("own " + name).utf8).write(to: kept.appendingPathComponent(name))
        }
        try Data("someone else's".utf8).write(to: ext.appendingPathComponent("OpenGLMemory"))
        func own(_ name: String) throws -> Bool { try Data(contentsOf: ext.appendingPathComponent(name)) == Data(("own " + name).utf8) }
        try restoreClassicOpenGL(vol, known: known)
        try check(try own("OpenGLEngine") && !(try own("OpenGLMemory")), "Mac OS 9: the disk's own OpenGL back, a foreign file kept")
        try restoreClassicOpenGL(vol, known: known)
        try check(try own("OpenGLEngine") && !fm.fileExists(atPath: kept.appendingPathComponent("OpenGLEngine").path),
            "Mac OS 9: OpenGL restored once")
    }
    jaguar.gpu = "9700"
    try reject { try jaguar.validate() }
    jaguar.gpu = nil
    panther.cpu = "7400"
    try check(
        gpuChoices(panther, all: true).map { $0.id } == ["9700", "9000"] && gpuChoices(panther).count == 1
            && !resources.arguments(panther, folder, cd: nil).contains("--radeon-id"),
        "Panther: the Radeon 9700 by default")
    panther.gpu = "9000"
    try panther.validate()
    panther.gpu = nil
    /* Jaguar and Panther: the installer at 1024 x 768 (it draws from VRAM 0), the installed system at the screen's size */
    try check(
        resources.environment(.installer, jaguar)["PT_EDID_MODE"] == "1024x768"
            && resources.environment(.ready, jaguar)["PT_EDID_MODE"] == "screen"
            && resources.environment(.toolsPending, panther)["PT_EDID_MODE"] == "screen"
            && resources.environment(.installer, item)["PT_EDID_MODE"] == "screen", "Jaguar and Panther: the screen after the installer")
    try check(
        [jaguar, panther, item].allSatisfy { resources.environment(.ready, $0)["PT_SCREEN_AT"] == nil }
            && resources.environment(.installer, jaguar)["PT_SCREEN_AT"] == nil,
        "The screen where the firmware puts it for every system (b6-c178)")
    /* Display profiles (b6-c307): the Apple silicon Macs' screens and three external ones, in points */
    func mac(_ w: Double, _ h: Double, notch: Double, menu: Double, scale: Double = 2) -> HostScreen {
        HostScreen(
            safeW: w, safeH: h - notch, visibleX: 0, visibleY: 64, visibleW: w, visibleH: h - menu - 64, title: 28, scale: scale)
    }
    let air13 = mac(1440, 900, notch: 0, menu: 24), air136 = mac(1470, 956, notch: 32, menu: 32)
    let imac = mac(2240, 1260, notch: 0, menu: 24), ext1x = mac(2560, 1440, notch: 0, menu: 24, scale: 1)
    func pm(_ s: HostScreen, _ classic: Bool, _ card: String, _ full: Bool, fixed: Bool = false) -> String {
        profileMode(s, classic: classic, card: card, fullScreen: full, fixed: fixed).mode
    }
    try check(
        pm(air136, false, "9700", true) == "screen" && pm(air13, false, "9700", true) == "1408x900"
            && pm(imac, false, "9700", true) == "screen" && pm(imac, false, "9000", true) == "2048x1260"
            && pm(air136, false, "9700", false) == "1408x832" && pm(air136, true, "9000", true) == "1408x924"
            && pm(air13, true, "9000", false) == "1408x784" && pm(ext1x, true, "9000", true) == "2048x1440"
            && pm(imac, true, "9000", false) == "1472x762"
            && pm(air136, true, "v5500", false, fixed: true) == "1024x768"
            && profileMode(mac(3008, 1692, notch: 0, menu: 24), classic: false, card: "9700", system: "Panther", fullScreen: true,
                fixed: false).mode == "2560x1692", "Display profiles: the modes of b6-c307")
    for s in [air13, air136, imac, ext1x, mac(1710, 1112, notch: 32, menu: 32), mac(1512, 982, notch: 32, menu: 37),
        mac(1728, 1117, notch: 32, menu: 37), mac(1920, 1080, notch: 0, menu: 24, scale: 1), mac(1920, 1080, notch: 0, menu: 24),
        mac(2560, 1440, notch: 0, menu: 24), mac(3008, 1692, notch: 0, menu: 24)]
    {
        for (classic, card) in [(false, "9700"), (false, "9000"), (true, "9000")] {
            for full in [false, true] {
                let p = profileMode(s, classic: classic, card: card, fullScreen: full, fixed: false)
                if p.mode == "screen" { continue }
                let d = p.mode.split(separator: "x").compactMap { Int($0) }, k = p.width / Double(d[0])
                let (aw, ah) = full ? (s.safeW, s.safeH) : (s.visibleW, s.visibleH - s.title)
                try check(
                    d.count == 2 && d[0] % 64 == 0 && (640...(card.hasPrefix("9000") ? 2048 : 4096)).contains(d[0])
                        && (480...4096).contains(d[1]) && p.height == Double(d[1]) * k && p.width <= aw && p.height <= ah
                        && ah - p.height < 3 && (k * s.scale).rounded() == k * s.scale && (k == 1 || (classic && s.scale > 1))
                        && (!classic || (d[0] >= 1216 && d[1] >= 608)),
                    "Display profile \(p.mode) for \(classic ? "Mac OS 9" : "OS X") on \(card), \(s)")
            }
        }
    }
    var shown = nine
    shown.profile = "window"
    let windowed = resources.environment(.installer, shown, screen: air136)
    shown.profile = "fullscreen"
    let full = resources.environment(.ready, shown, screen: air136)
    shown.profile = "custom"
    try check(
        windowed["PT_FULLSCREEN"] == nil && windowed["PT_EDID_MODE"] == "1408x832" && windowed["PT_FIT"] == "1"
            && windowed["PT_WINDOW_FRAME"] == "{{31.0, 64.0}, {1408.0, 860.0}}" && full["PT_FULLSCREEN"] == "1"
            && full["PT_EDID_MODE"] == "1408x924" && full["PT_HOST_SCREEN"] == "1472x924" && full["PT_WINDOW_FRAME"] != nil
            && resources.environment(.ready, shown, screen: air136)["PT_EDID_MODE"] == "screen/1.5"
            && resources.environment(.installer, jaguar, screen: air136)["PT_EDID_MODE"] == "1024x768"
            && Installation(installer: "x", installerIdentity: item.installerIdentity).displayProfile == "window",
        "Display profiles: window, full screen and Custom in the engine's environment")
    /* The window as it was left (GitHub #17, #25): both modes for the engine's restarts; window.state at the next start */
    var left = windowed
    applyWindowState("full", &left, screen: air136)
    var framed = full
    applyWindowState("{{100, 120}, {900, 600}}", &framed, screen: air136)
    var away = windowed
    applyWindowState("{{3000, 120}, {900, 600}}", &away, screen: air136)
    var custom = resources.environment(.ready, shown, screen: air136)
    applyWindowState("full", &custom, screen: air136)
    try check(
        windowed["PT_FULLSCREEN_MODE"] == "1408x924" && windowed["PT_WINDOW_MODE"] == "1408x832"
            && left["PT_FULLSCREEN"] == "1" && left["PT_EDID_MODE"] == "1408x924"
            && framed["PT_FULLSCREEN"] == nil && framed["PT_EDID_MODE"] == "1408x832"
            && framed["PT_WINDOW_FRAME"] == "{{100, 120}, {900, 600}}"
            && away == windowed && custom["PT_FULLSCREEN_MODE"] == nil && custom["PT_EDID_MODE"] == "screen/1.5",
        "Window state: full screen or the frame comes back at the next start; off the screen or Custom it does not")
    /* GitHub #17: Mac OS X's display driver offers the other profile's mode as well (PT_HOST_SCREEN) */
    var tigerWindow = item
    tigerWindow.profile = "window"
    var tigerFull = item
    tigerFull.profile = "fullscreen"
    try check(
        resources.environment(.ready, tigerWindow, screen: air136)["PT_HOST_SCREEN"] == "1472x924"
            && resources.environment(.ready, tigerFull, screen: air136)["PT_HOST_SCREEN"] == "1408x832"
            && resources.environment(.installer, jaguar, screen: air136)["PT_HOST_SCREEN"] == nil,
        "Mac OS X: the other display profile's mode for the display driver, not for a fixed installer")
    /* A machine without a system (owner 14.12, dev1): every single processor and card, the mouse and GMAC, no Tools and
     * no camera, 1024 x 768, the web gateway off unless chosen; its CD started from while its disk is blank */
    let bios = InstallerIdentity(version: "bios", build: "experimental")
    try check(bios.system == "PtolemyBIOS" && bios.bios && !bios.tools && !bios.classic && !bios.early, "No system: its identity")
    var bare = Installation(installer: "/x/morphos.iso", installerIdentity: bios)
    bare.phase = .ready
    bare.cpu = "7455"
    try bare.validate()
    let used = root.appendingPathComponent("bare.ptolemy")
    try fm.createDirectory(at: used.appendingPathComponent("Tiger.sparsebundle/bands"), withIntermediateDirectories: true)
    try Data([0x45, 0x52, 2, 0]).write(to: used.appendingPathComponent("Tiger.sparsebundle/bands/0"))
    let fresh = resources.arguments(bare, folder, cd: bare.installer), later = resources.arguments(bare, used, cd: bare.installer)
    let bareEnv = resources.environment(.ready, bare, screen: air136)
    try check(
        cpuChoices(bare).map { $0.id } == ["750", "7400", "7447a", "7455"] && gpuChoices(bare).map { $0.id } == ["9700", "9000", "7500"]
            && bare.diskArguments.contains("NONE") && !bare.diskArguments.contains("-fs")
            && fresh.contains("--boot-cd") && fresh.contains("/x/morphos.iso") && !later.contains("--boot-cd") && later.contains("--cd")
            && fresh.contains("--pointer-as-mouse") && fresh.contains("--network-gmac") && vramArg(bare) == "128"
            && (try? resources.toolsDigest(bios)) == nil && bareEnv["PT_EDID_MODE"] == "1024x768" && bareEnv["PT_CAMERA"] == "0"
            && bareEnv["PT_WEB"] == "0" && bareEnv["PT_ANTIKYTHERA"] == "0",
        "No system: every processor and card, a blank disk, its CD while the disk is blank, no Tools, the gateway off")
    bare.gpu = "7500"
    try bare.validate()
    let r100 = resources.arguments(bare, used, cd: nil)
    bare.webGateway = true
    try check(
        r100.firstIndex(of: "--radeon-id").map { r100[$0 + 1] == "5157" } == true && vramArg(bare) == "64" && !r100.contains("--cd")
            && resources.environment(.ready, bare, screen: air136)["PT_WEB"] == nil, "No system: the Radeon 7500, the gateway when chosen")
    /* The web gateway in the settings (GitHub #27): on for the Mac systems by default, off when chosen */
    var offline = item
    offline.webGateway = false
    try offline.validate()
    try check(
        item.gateway && resources.environment(.ready, item)["PT_WEB"] == nil
            && resources.environment(.ready, offline)["PT_WEB"] == "0" && resources.environment(.ready, offline)["PT_ANTIKYTHERA"] == "0",
        "Web gateway: on by default, off when chosen")
    /* Mac OS X 10.0 gets the first Radeon (1002:5144); its card says so (GitHub #34) */
    var cheetah = puma
    cheetah.installerIdentity = InstallerIdentity(version: "10.0.3", build: "4P13")
    try cheetah.validate()
    let ca = resources.arguments(cheetah, folder, cd: nil)
    try check(
        gpuChoices(cheetah)[0].id == "7500" && gpuChoices(cheetah)[0].name == "ATI Radeon Mac Edition"
            && ca.firstIndex(of: "--radeon-id").map { ca[$0 + 1] == "5144" } == true, "10.0: the first Radeon, named so")
    // #39: switching the gateway off still permits traffic. Offline must omit both Ethernet models.
    for machine in [item, leopard, panther, jaguar, puma, cheetah, nine, bare] {
        let saved = try JSONEncoder().encode(machine)
        var test = try JSONDecoder().decode(Installation.self, from: saved)
        try check(test.networkMode != .off, "Existing machine lost its network")
        let original = resources.arguments(test, folder, cd: nil)
        test.networkMode = .off
        test = try JSONDecoder().decode(Installation.self, from: JSONEncoder().encode(test))
        for phase in [InstallPhase.installer, .toolsPending, .ready] {
            let cd = phase == .installer ? "/dev/rdisk20" : nil
            let args = resources.arguments(test, folder, cd: cd)
            let normal = resources.arguments(machine, folder, cd: cd)
            let env = resources.environment(phase, test)
            try check(test.networkMode == .off && !test.gateway && args == normal.filter { !$0.hasPrefix("--network-") }
                && ["PT_DEV_NET", "PT_WEB", "PT_ANTIKYTHERA", "PT_UPDATE_OFFER"].allSatisfy { env[$0] == "0" },
                "Offline machine still has a network path or lost a non-network option")
        }
        for mode in [NetworkMode.direct, .gateway] {
            test.networkMode = mode
            try check(test.networkMode == mode && test.gateway == (mode == .gateway)
                && resources.arguments(test, folder, cd: nil) == original, "Restoring Ethernet changed the machine")
        }
    }
    let os9Disk = root.appendingPathComponent("OS9")
    try fm.createDirectory(
        at: os9Disk.appendingPathComponent("System Folder/Control Panels"), withIntermediateDirectories: true)
    try Data("cdev".utf8).write(to: os9Disk.appendingPathComponent("System Folder/Control Panels/Energy Saver"))
    try disableEnergySaver(os9Disk)
    try disableEnergySaver(os9Disk)
    try check(
        fm.fileExists(atPath: os9Disk.appendingPathComponent("System Folder/Control Panels (Disabled)/Energy Saver").path)
            && !fm.fileExists(atPath: os9Disk.appendingPathComponent("System Folder/Control Panels/Energy Saver").path),
        "Energy Saver set aside in Control Panels (Disabled)")
    for cpu in cpus {
        var chosen = item
        chosen.cpu = cpu.id
        let args = resources.arguments(chosen, folder, cd: nil)
        try check(
            args.contains("--window") && args.firstIndex(of: "--cpu").map { args[$0 + 1] == (cpu.id == "7447a-dual" ? "7447a" : cpu.id) } == true,
            "Explicit CPU launch contract")
        try check((resources.environment(.ready, chosen)["PT_CPUS"] == "2") == (cpu.id == "7447a-dual"), "Dual G4 asks the engine for two CPUs")
        var paced = chosen  // CPU Speed (owner 15.12): kept with the machine, from the start once it is installed
        paced.cpuSpeed = 35
        paced = try JSONDecoder().decode(Installation.self, from: JSONEncoder().encode(paced))
        try check(resources.environment(.ready, paced)["PT_CPU_SPEED"] == "35" && resources.environment(.installer, paced)["PT_CPU_SPEED"] == nil
            && resources.environment(.ready, chosen)["PT_CPU_SPEED"] == nil && resources.environment(.ready, chosen)["PT_CPU_STEPS"]?.contains("|100:") == true
            && hostG4MHz >= 3000, "CPU Speed setting")
        let g4 = cpuSpeedSteps("7447a"), g3 = cpuSpeedSteps("750")  // real processors, some 12 steps, rising, this Mac at 100
        try check((10...16).contains(g4.count) && (8...16).contains(g3.count) && g4.last?.percent == 100 && g3.last?.percent == 100
            && zip(g4, g4.dropFirst()).allSatisfy { $0.percent < $1.percent } && zip(g3, g3.dropFirst()).allSatisfy { $0.percent < $1.percent }
            && g4[0].name.hasPrefix("PowerPC G4 ") && g3[0].name.hasPrefix("PowerPC G3 ") && g4.last?.name == "M"
            && g4.dropLast().last.map { $0.name.hasPrefix("M · ") } == true, "CPU Speed: real processors, then M")
    }
    try check(legacy.display == nil && resources.environment(.ready, legacy)["PT_EDID_MODE"] == "screen", "No display mode: the screen's size")
    var wide = legacy
    wide.display = "1920x1080"
    try check(resources.environment(.ready, wide)["PT_EDID_MODE"] == "1920x1080", "A chosen display mode reaches the engine")
    wide.display = "1366x768"
    try reject { try wide.validate() }  // not in the driver's catalog
    try check(resources.environment(.ready, legacy)["PT_UPSCALE"] == "1", "MetalFX scaling on without a setting")
    var plain = legacy
    plain.upscale = false
    try check(resources.environment(.ready, plain)["PT_UPSCALE"] == "0", "MetalFX scaling off when the setting says so")
    try check(
        resources.environment(.ready, legacy)["OPTICS_INTERNAL"] == defaultRenderScale && defaultRenderScale == "1.5",
        "3D at 1.5x without a setting")
    for choice in renderScales {
        var sharp = legacy
        sharp.renderScale = choice
        try sharp.validate()
        try check(resources.environment(.ready, sharp)["OPTICS_INTERNAL"] == choice, "A chosen 3D resolution reaches the engine")
    }
    var blurred = legacy
    blurred.renderScale = "3"
    try reject { try blurred.validate() }  // not one of the engine's
    let oldFast = getenv("PT_CPU_FAST").map { String(cString: $0) }
    setenv("PT_CPU_FAST", "0", 1)
    try check(resources.environment(.ready)["PT_CPU_FAST"] == "0", "CPU profile opt-out survives launcher")
    if let oldFast = oldFast { setenv("PT_CPU_FAST", oldFast, 1) } else { unsetenv("PT_CPU_FAST") }

    try check(a.contains("--network-user") && !a.contains("--network-gmac"), "Tiger: RTL8139 on the user network")
    try check(
        a.contains("--boot-cd") && !a.contains("--overlay") && resources.environment(.installer)["PT_RESTART"] == "exit"
            && resources.environment(.ready)["PT_FULLSCREEN"] == "1", "Installer/ready launch contract")
    let mounted = try plistData(["images": [["image-path": installer.path]]])
    try reject { try ImageMount.requireDetached(installer, execute: { _, _ in mounted }) }
    var detached = [String]()
    let attachment = try plistData([
        "system-entities": [["dev-entry": "/dev/disk25"], ["dev-entry": "/dev/disk25s3", "mount-point": volume.path]]
    ])
    var mediaID: UInt64 = 55
    let mount = try ImageMount(
        image: installer, readOnly: true,
        execute: { _, args in
            if args.first == "info" { return try plistData(["images": []]) }
            if args.first == "attach" {
                try check(args.contains("-readonly"), "Installer must mount read-only")
                return attachment
            }
            detached = args
            return Data()
        }, identity: { _ in mediaID })
    let shadowed = try ImageMount(
        image: installer, readOnly: false, shadow: root.appendingPathComponent("installer.shadow"),
        execute: { _, args in
            if args.first == "info" { return try plistData(["images": []]) }
            if args.first == "attach" {
                try check(
                    args.contains("-shadow") && !args.contains("-readonly"), "Writable installer only through a shadow")
                return attachment
            }
            return Data()
        }, identity: { _ in mediaID })
    try shadowed.close()
    mediaID = 56
    try reject { try mount.close() }
    try check(detached.isEmpty, "Recycled disk number was not ejected")
    mediaID = 55
    try mount.close()
    try check(detached == ["detach", "/dev/disk25"], "Exact owned image detach")
    let previous = ProcessInfo.processInfo.environment["PT_R1_UX"]
    setenv("PT_R1_UX", "0", 1)
    try check(resources.environment(.ready)["PT_R1_UX"] == "0", "Explicit UX opt-out must survive the product wrapper")
    if let previous = previous { setenv("PT_R1_UX", previous, 1) } else { unsetenv("PT_R1_UX") }
    let logs = root.appendingPathComponent("Logs")
    try fm.createDirectory(at: logs, withIntermediateDirectories: false)
    try Data().write(to: logs.appendingPathComponent("session-\(UUID().uuidString).log"))
    try Data().write(to: logs.appendingPathComponent("installation.json"))
    for _ in 0..<3 { try openSessionLog(logs).1.close() }
    try check(
        Set(try fm.contentsOfDirectory(atPath: logs.path)) == [
            "session.log", "session-previous.log", "installation.json",
        ], "Session logs: this run's and the previous one")
    /* PTA1 reply protocol (engine src/agent.c): an accepted command replies kind 0/status 0,
     * an error kind 1/status 1, status kind 2/status 0, truncated output kind 3. Decode real
     * reply header bytes the way AgentClient does, rather than grepping its source. */
    func replyHeader(_ kind: UInt32, _ status: UInt32, _ count: Int) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 16)
        h[0] = 0x50; h[1] = 0x54; h[2] = 0x41; h[3] = 0x31 // "PTA1"
        h[4] = UInt8((kind >> 24) & 0xff); h[5] = UInt8((kind >> 16) & 0xff)
        h[6] = UInt8((kind >> 8) & 0xff); h[7] = UInt8(kind & 0xff)
        h[8] = UInt8((status >> 24) & 0xff); h[9] = UInt8((status >> 16) & 0xff)
        h[10] = UInt8((status >> 8) & 0xff); h[11] = UInt8(status & 0xff)
        h[12] = UInt8((count >> 24) & 0xff); h[13] = UInt8((count >> 16) & 0xff)
        h[14] = UInt8((count >> 8) & 0xff); h[15] = UInt8(count & 0xff)
        return h
    }
    let output = AgentClient.decodeReplyHeader(replyHeader(0, 0, 4))
    try check(output?.kind == 0 && output?.status == 0 && output?.count == 4,
              "PTA1 command output decodes as kind 0/status 0 with a 4-byte body")
    let error = AgentClient.decodeReplyHeader(replyHeader(1, 1, 0))
    try check(error?.kind == 1 && error?.status == 1 && error?.count == 0,
              "PTA1 error reply decodes as kind 1/status 1")
    let status = AgentClient.decodeReplyHeader(replyHeader(2, 0, 0))
    try check(status?.kind == 2 && status?.status == 0 && status?.count == 0,
              "PTA1 status reply decodes as kind 2/status 0")
    let denied = AgentClient.decodeReplyHeader(replyHeader(1, 5, 0))
    try check(denied?.kind == 1 && denied?.status == 5,
              "PTA1 denied access decodes as kind 1/status 5 (PTA_DENIED)")
    let cancelled = AgentClient.decodeReplyHeader(replyHeader(1, 6, 0))
    try check(cancelled?.kind == 1 && cancelled?.status == 6,
              "PTA1 cancellation decodes as kind 1/status 6 (PTA_CANCELLED)")
    var badMagic = replyHeader(0, 0, 0); badMagic[0] = 0x58
    try check(AgentClient.decodeReplyHeader(badMagic) == nil, "PTA1 bad magic is rejected")
    try check(AgentClient.decodeReplyHeader([0x50, 0x54]) == nil, "PTA1 short header is rejected")
    print(
        "PASS: Mac OS 9, Jaguar and Panther machines, PPC/Intel image controls, sparse disk recipe, locks, atomic create/resize rollback, one resize backup, session logs, native Tools checksums/idempotence and launch policy"
    )
}
