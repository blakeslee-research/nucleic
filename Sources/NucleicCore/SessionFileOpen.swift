import Foundation
@_spi(HostSafety) import HydrangeaHostSafety

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// How the app opens, reads, creates, replaces and removes the files it keeps BY NAME inside a
/// session directory (`<sessions root>/<session>/`): the render-index and settled-history side
/// files, the transcript itself for reads by path (the render-index seam check, `hydrate`,
/// `previewEvents`, the index rebuild and `SessionDiagnosticReport`), and the host-git files it reads
/// and writes by descriptor.
///
/// Since round U1 of OPT-2.6 this is ONE implementation shared with the hydrangea package:
/// `DescriptorFileOpen` in HydrangeaHostSafety, reached through its `HostSafety` SPI (every file that
/// uses a member needs `@_spi(HostSafety) import HydrangeaHostSafety`). Its documentation states the
/// rules: no link followed at the final name (`O_NOFOLLOW`), no blocking on a special file
/// (`O_NONBLOCK`, cleared on a regular file), the regular-file decision by `fstat` on the descriptor,
/// `O_CREAT | O_EXCL` creates, rename-over-the-name installs, bounded reads (`EFBIG`), and what they do
/// NOT cover (intermediate directories, hard links, two opens by path, `SIGBUS` on a mapped file cut
/// short).
///
/// Windows: the shared container mounts the sessions root there too (the `shared` branch of
/// `SessionController.containerSpec` has no Windows gate); the shared type keeps the Foundation
/// behaviour there, which does not guard against links or special files (that branch is not compiled
/// today).
typealias SessionFileOpen = DescriptorFileOpen

/// How the app classifies a refused or failed open (its own policy: which errnos mean "absent" and
/// which mean "hostile, worth a log line").
extension DescriptorFileOpen.Failure {
    var isMissing: Bool {
        #if os(Windows)
        return code == ENOENT
        #else
        return code == ENOENT || code == ENOTDIR
        #endif
    }

    /// The entry exists but is a link, a directory or another special file.
    var isNotRegularFile: Bool {
        #if os(Windows)
        return code == EISDIR || code == EINVAL
        #else
        return code == ELOOP || code == EISDIR || code == EINVAL || code == ENXIO
            || code == EMLINK || code == ENODEV || code == EOPNOTSUPP
        #endif
    }

    var isTooLarge: Bool { code == EFBIG }

    /// The entry is hostile or unusable (not merely absent): worth one log line.
    var isRefusal: Bool { isNotRegularFile || isTooLarge }
}
