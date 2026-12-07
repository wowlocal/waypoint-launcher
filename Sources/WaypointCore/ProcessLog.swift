import Darwin
import Foundation

enum ProcessLog {
    static func openWriter(pid: pid_t, matching: (String, vinfo_stat) -> Bool) -> FileHandle? {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return nil }
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / MemoryLayout<proc_fdinfo>.stride + 32)
        let size = descriptors.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard size > 0 else { return nil }
        for descriptor in descriptors.prefix(Int(size) / MemoryLayout<proc_fdinfo>.stride)
            where descriptor.proc_fdtype == PROX_FDTYPE_VNODE {
            var info = vnode_fdinfowithpath()
            let length = Int32(MemoryLayout.size(ofValue: info))
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, length) == length,
                  info.pfi.fi_openflags & UInt32(FWRITE) != 0 else { continue }
            let node = info.pvip.vip_vi.vi_stat
            let path = withUnsafeBytes(of: &info.pvip.vip_path) {
                String(decoding: $0.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            guard matching(path, node) else { continue }
            let file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { continue }
            var metadata = stat()
            if fstat(file, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG,
               metadata.st_ino == node.vst_ino, UInt32(bitPattern: metadata.st_dev) == node.vst_dev {
                return FileHandle(fileDescriptor: file, closeOnDealloc: true)
            }
            close(file)
        }
        return nil
    }
}
