// Mount one SMB share at a chosen directory through NetFS, with no UI.
// Used by the netfs mode of smb-mount.sh; see README.md.

import Foundation
import NetFS

func usage() -> Never {
    FileHandle.standardError.write(
        "usage: netfs-mount.swift [--loopback] <smb-url> <mount-dir>\n".data(using: .utf8)!)
    exit(64)
}

var loopback = false
var positional: [String] = []
for arg in CommandLine.arguments.dropFirst() {
    switch arg {
    case "--loopback":
        loopback = true
    case let flag where flag.hasPrefix("-"):
        usage()
    default:
        positional.append(arg)
    }
}
guard positional.count == 2,
      let url = URL(string: positional[0]),
      url.scheme?.lowercased() == "smb"
else {
    usage()
}
let dir = positional[1]

let openOpts = NSMutableDictionary()
openOpts[kNAUIOptionKey] = kNAUIOptionNoUI  // fail, never prompt
if loopback {
    openOpts[kNetFSAllowLoopbackKey] = true
}

let mountOpts = NSMutableDictionary()
mountOpts[kNetFSMountAtMountDirKey] = true
mountOpts[kNetFSSoftMountKey] = true  // a dead server must not hang Finder
mountOpts[kNetFSMountFlagsKey] = NSNumber(value: MNT_DONTBROWSE)  // off the sidebar

var mountPoints: Unmanaged<CFArray>?
let rc = NetFSMountURLSync(url as CFURL, URL(fileURLWithPath: dir) as CFURL,
                           nil, nil, openOpts, mountOpts, &mountPoints)
if rc != 0 {
    FileHandle.standardError.write("rc=\(rc)\n".data(using: .utf8)!)
    exit(1)
}
exit(0)
