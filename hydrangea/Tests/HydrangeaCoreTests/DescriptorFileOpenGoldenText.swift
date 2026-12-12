// Golden values of the U1 capture (`DescriptorFileOpenGoldenTests.swift`), captured at the round's base from the
// OLD implementations. One row per line, sorted. Raw literals: a row's `\n` is two characters.
// Linux: captured at the base (opt26-u1-base, 6568e3d6a) in a Linux container, Swift 6.3.3, as root (so no
// unreadable rows). Darwin: captured at the same base on the build Mac (as the user, so with the unreadable rows).
// Function names longer than the 34-character column are cut (the rows stay distinct).

enum DescriptorFileOpenGoldenText {
    static let linux = #"""
        app  createExclusive(mode:600)          at-limit        -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          dangling        -> errno EEXIST | sentinel=same entry=same target=absent fds=+0
        app  createExclusive(mode:600)          device          -> errno EEXIST | sentinel=same fds=+0
        app  createExclusive(mode:600)          directory       -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          empty           -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          fifo            -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          link-last       -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          link-parent     -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          missing         -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0) fds=+0
        app  createExclusive(mode:600)          missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          over-limit      -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          regular         -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          socket          -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          at-limit        -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          dangling        -> errno EEXIST | sentinel=same entry=same target=absent fds=+0
        app  createExclusive(mode:666)          device          -> errno EEXIST | sentinel=same fds=+0
        app  createExclusive(mode:666)          directory       -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          empty           -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          fifo            -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          link-last       -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          link-parent     -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          missing         -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0) fds=+0
        app  createExclusive(mode:666)          missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          over-limit      -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          regular         -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          socket          -> errno EEXIST | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor: -1)         missing         -> nil | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            at-limit        -> identity == stat(name) | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  identity(ofDescriptor:)            device          -> errno EINVAL | sentinel=same fds=+0
        app  identity(ofDescriptor:)            directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            empty           -> identity == stat(name) | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            link-parent     -> identity == stat(name) | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            over-limit      -> identity == stat(name) | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            regular         -> identity == stat(name) | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            socket          -> errno ENXIO | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 at-limit        -> size=4096 identity==stat(name) | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  inspectRegularFile                 device          -> errno EINVAL | sentinel=same fds=+0
        app  inspectRegularFile                 directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 empty           -> size=0 identity==stat(name) | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 link-parent     -> size=12 identity==stat(name) | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 over-limit      -> size=4097 identity==stat(name) | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 regular         -> size=17 identity==stat(name) | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 socket          -> errno ENXIO | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  mapRegularFile(limit:)             device          -> errno EINVAL | sentinel=same fds=+0
        app  mapRegularFile(limit:)             directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             over-limit      -> errno EFBIG | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             socket          -> errno ENXIO | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:-1)           empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:-1)           regular         -> errno EFBIG | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  mapRegularFile(limit:strategy:auto device          -> errno EINVAL | sentinel=same fds=+0
        app  mapRegularFile(limit:strategy:auto directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto over-limit      -> errno EFBIG | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto socket          -> errno ENXIO | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  mapRegularFile(limit:strategy:map) device          -> errno EINVAL | sentinel=same fds=+0
        app  mapRegularFile(limit:strategy:map) directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) over-limit      -> errno EFBIG | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) socket          -> errno ENXIO | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  mapRegularFile(limit:strategy:read device          -> errno EINVAL | sentinel=same fds=+0
        app  mapRegularFile(limit:strategy:read directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read over-limit      -> errno EFBIG | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read socket          -> errno ENXIO | sentinel=same entry=same fds=+0
        app  openExisting(append)               at-limit        -> fd reg w+append cloexec | sentinel=same entry=same fds=+0
        app  openExisting(append)               dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  openExisting(append)               device          -> errno EINVAL | sentinel=same fds=+0
        app  openExisting(append)               directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  openExisting(append)               empty           -> fd reg w+append cloexec | sentinel=same entry=same fds=+0
        app  openExisting(append)               fifo            -> errno ENXIO | sentinel=same entry=same fds=+0
        app  openExisting(append)               link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  openExisting(append)               link-parent     -> fd reg w+append cloexec | sentinel=same entry=same fds=+0
        app  openExisting(append)               missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  openExisting(append)               missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  openExisting(append)               over-limit      -> fd reg w+append cloexec | sentinel=same entry=same fds=+0
        app  openExisting(append)               parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  openExisting(append)               regular         -> fd reg w+append cloexec | sentinel=same entry=same fds=+0
        app  openExisting(append)               socket          -> errno ENXIO | sentinel=same entry=same fds=+0
        app  openExisting(read)                 at-limit        -> fd reg r cloexec | sentinel=same entry=same fds=+0
        app  openExisting(read)                 dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  openExisting(read)                 device          -> errno EINVAL | sentinel=same fds=+0
        app  openExisting(read)                 directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  openExisting(read)                 empty           -> fd reg r cloexec | sentinel=same entry=same fds=+0
        app  openExisting(read)                 fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  openExisting(read)                 link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  openExisting(read)                 link-parent     -> fd reg r cloexec | sentinel=same entry=same fds=+0
        app  openExisting(read)                 missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  openExisting(read)                 missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  openExisting(read)                 over-limit      -> fd reg r cloexec | sentinel=same entry=same fds=+0
        app  openExisting(read)                 parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  openExisting(read)                 regular         -> fd reg r cloexec | sentinel=same entry=same fds=+0
        app  openExisting(read)                 socket          -> errno ENXIO | sentinel=same entry=same fds=+0
        app  openExisting(read)+swap            regular         -> identity!=name read=bytes(17) "regular-contents\n" | sentinel=same entry=reg(12) fds=+0
        app  openExisting(write)                at-limit        -> fd reg w cloexec | sentinel=same entry=same fds=+0
        app  openExisting(write)                dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  openExisting(write)                device          -> errno EINVAL | sentinel=same fds=+0
        app  openExisting(write)                directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  openExisting(write)                empty           -> fd reg w cloexec | sentinel=same entry=same fds=+0
        app  openExisting(write)                fifo            -> errno ENXIO | sentinel=same entry=same fds=+0
        app  openExisting(write)                link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  openExisting(write)                link-parent     -> fd reg w cloexec | sentinel=same entry=same fds=+0
        app  openExisting(write)                missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  openExisting(write)                missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  openExisting(write)                over-limit      -> fd reg w cloexec | sentinel=same entry=same fds=+0
        app  openExisting(write)                parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  openExisting(write)                regular         -> fd reg w cloexec | sentinel=same entry=same fds=+0
        app  openExisting(write)                socket          -> errno ENXIO | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:-1)          empty           -> errno EFBIG | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:-1)          regular         -> errno EFBIG | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:0)           empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:0)           regular         -> errno EFBIG | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  readRegularFile(limit:4096)        device          -> errno EINVAL | sentinel=same fds=+0
        app  readRegularFile(limit:4096)        directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        over-limit      -> errno EFBIG | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        socket          -> errno ENXIO | sentinel=same entry=same fds=+0
        app  removeEntry                        at-limit        -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        dangling        -> ok | sentinel=same entry=none target=absent fds=+0
        app  removeEntry                        directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  removeEntry                        empty           -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        fifo            -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        link-last       -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        link-parent     -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        missing         -> ok | sentinel=same entry=same fds=+0
        app  removeEntry                        missing-parent  -> ok | sentinel=same entry=same fds=+0
        app  removeEntry                        over-limit      -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  removeEntry                        regular         -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        socket          -> ok | sentinel=same entry=none fds=+0
        app  replaceEntry(from: missing)        regular         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  replaceEntry(from:to:)             at-limit        -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             dangling        -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) target=absent fds=+0
        app  replaceEntry(from:to:)             directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  replaceEntry(from:to:)             empty           -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             fifo            -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             link-last       -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             link-parent     -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             missing         -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  replaceEntry(from:to:)             over-limit      -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  replaceEntry(from:to:)             regular         -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             socket          -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  temporaryPath(besides:)            missing         -> sameFolder=true shape=true distinct=true | sentinel=same entry=same fds=+0
        app  writeNewFile(mode:600)             missing         -> ok mode=asRef | sentinel=same entry=reg(2) fds=+0
        app  writeNewFile(mode:600)             regular         -> ok mode=asRef | sentinel=same entry=reg(2) fds=+0
        app  writeNewFile(mode:666)             at-limit        -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             dangling        -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) target=absent fds=+0
        app  writeNewFile(mode:666)             directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  writeNewFile(mode:666)             empty           -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             fifo            -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             link-last       -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             link-parent     -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             missing         -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  writeNewFile(mode:666)             over-limit      -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  writeNewFile(mode:666)             regular         -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             socket          -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        pkg  createExclusive(mode:600)          at-limit        -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          dangling        -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same target=absent fds=+0
        pkg  createExclusive(mode:600)          device          -> cocoa fileWriteUnknown errno EEXIST | sentinel=same fds=+0
        pkg  createExclusive(mode:600)          directory       -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          empty           -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          fifo            -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          link-last       -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          link-parent     -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          missing         -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0) fds=+0
        pkg  createExclusive(mode:600)          missing-parent  -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          over-limit      -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          parent-is-file  -> cocoa fileWriteUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          regular         -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          socket          -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up at-limit        -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up dangling        -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same target=absent fds=+0
        pkg  createExclusive(mode:666,access:up device          -> cocoa fileWriteUnknown errno EEXIST | sentinel=same fds=+0
        pkg  createExclusive(mode:666,access:up directory       -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up empty           -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up fifo            -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up link-last       -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up link-parent     -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up missing         -> fd reg rw cloexec mode=asRef | sentinel=same entry=reg(0) fds=+0
        pkg  createExclusive(mode:666,access:up missing-parent  -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up over-limit      -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up parent-is-file  -> cocoa fileWriteUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up regular         -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up socket          -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createTruncated                    at-limit        -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0):sameino fds=+0
        pkg  createTruncated                    dangling        -> cocoa fileWriteUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  createTruncated                    directory       -> cocoa fileWriteUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  createTruncated                    empty           -> fd reg w cloexec mode=asRef | sentinel=same entry=same fds=+0
        pkg  createTruncated                    fifo            -> cocoa fileWriteUnknown errno ENXIO | sentinel=same entry=same fds=+0
        pkg  createTruncated                    link-last       -> cocoa fileWriteUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  createTruncated                    link-parent     -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0):sameino fds=+0
        pkg  createTruncated                    missing         -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0) fds=+0
        pkg  createTruncated                    missing-parent  -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  createTruncated                    over-limit      -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0):sameino fds=+0
        pkg  createTruncated                    parent-is-file  -> cocoa fileWriteUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  createTruncated                    regular         -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0):sameino fds=+0
        pkg  createTruncated                    socket          -> cocoa fileWriteUnknown errno ENXIO | sentinel=same entry=same fds=+0
        pkg  mappedContents                     at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        pkg  mappedContents                     dangling        -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  mappedContents                     device          -> cocoa fileReadUnknown errno EINVAL | sentinel=same fds=+0
        pkg  mappedContents                     directory       -> cocoa fileReadUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents                     empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  mappedContents                     fifo            -> cocoa fileReadUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  mappedContents                     link-last       -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  mappedContents                     link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents                     missing         -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents                     missing-parent  -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents                     over-limit      -> bytes(4097) fnv=f90668f76ee977df | sentinel=same entry=same fds=+0
        pkg  mappedContents                     parent-is-file  -> cocoa fileReadUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents                     regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents                     socket          -> cocoa fileReadUnknown errno ENXIO | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) dangling        -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  mappedContents(strategy:automatic) device          -> cocoa fileReadUnknown errno EINVAL | sentinel=same fds=+0
        pkg  mappedContents(strategy:automatic) directory       -> cocoa fileReadUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) fifo            -> cocoa fileReadUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) link-last       -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) missing         -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) missing-parent  -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) over-limit      -> bytes(4097) fnv=f90668f76ee977df | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) parent-is-file  -> cocoa fileReadUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) socket          -> cocoa fileReadUnknown errno ENXIO | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       dangling        -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  mappedContents(strategy:map)       device          -> cocoa fileReadUnknown errno EINVAL | sentinel=same fds=+0
        pkg  mappedContents(strategy:map)       directory       -> cocoa fileReadUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       fifo            -> cocoa fileReadUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       link-last       -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       missing         -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       missing-parent  -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       over-limit      -> bytes(4097) fnv=f90668f76ee977df | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       parent-is-file  -> cocoa fileReadUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       socket          -> cocoa fileReadUnknown errno ENXIO | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      dangling        -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  mappedContents(strategy:read)      device          -> cocoa fileReadUnknown errno EINVAL | sentinel=same fds=+0
        pkg  mappedContents(strategy:read)      directory       -> cocoa fileReadUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      fifo            -> cocoa fileReadUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      link-last       -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      missing         -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      missing-parent  -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      over-limit      -> bytes(4097) fnv=f90668f76ee977df | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      parent-is-file  -> cocoa fileReadUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      socket          -> cocoa fileReadUnknown errno ENXIO | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 at-limit        -> fd reg r cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 dangling        -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  openExisting(read)                 device          -> cocoa fileReadUnknown errno EINVAL | sentinel=same fds=+0
        pkg  openExisting(read)                 directory       -> cocoa fileReadUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 empty           -> fd reg r cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 fifo            -> cocoa fileReadUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 link-last       -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 link-parent     -> fd reg r cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 missing         -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 missing-parent  -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 over-limit      -> fd reg r cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 parent-is-file  -> cocoa fileReadUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 regular         -> fd reg r cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 socket          -> cocoa fileReadUnknown errno ENXIO | sentinel=same entry=same fds=+0
        pkg  openExisting(read)+swap            regular         -> read=bytes(17) "regular-contents\n" | sentinel=same entry=reg(12) fds=+0
        pkg  openExisting(update)               at-limit        -> fd reg rw cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               dangling        -> cocoa fileWriteUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  openExisting(update)               device          -> cocoa fileWriteUnknown errno EINVAL | sentinel=same fds=+0
        pkg  openExisting(update)               directory       -> cocoa fileWriteUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               empty           -> fd reg rw cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               fifo            -> cocoa fileWriteUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               link-last       -> cocoa fileWriteUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               link-parent     -> fd reg rw cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               missing         -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               missing-parent  -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               over-limit      -> fd reg rw cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               parent-is-file  -> cocoa fileWriteUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               regular         -> fd reg rw cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               socket          -> cocoa fileWriteUnknown errno ENXIO | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                at-limit        -> fd reg w cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                dangling        -> cocoa fileWriteUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  openExisting(write)                device          -> cocoa fileWriteUnknown errno EINVAL | sentinel=same fds=+0
        pkg  openExisting(write)                directory       -> cocoa fileWriteUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                empty           -> fd reg w cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                fifo            -> cocoa fileWriteUnknown errno ENXIO | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                link-last       -> cocoa fileWriteUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                link-parent     -> fd reg w cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                missing         -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                missing-parent  -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                over-limit      -> fd reg w cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                parent-is-file  -> cocoa fileWriteUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                regular         -> fd reg w cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                socket          -> cocoa fileWriteUnknown errno ENXIO | sentinel=same entry=same fds=+0
        pkg  readContents(limit:-1)             empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  readContents(limit:-1)             regular         -> cocoa fileReadTooLarge | sentinel=same entry=same fds=+0
        pkg  readContents(limit:0)              empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  readContents(limit:0)              regular         -> cocoa fileReadTooLarge | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           dangling        -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  readContents(limit:4096)           device          -> cocoa fileReadUnknown errno EINVAL | sentinel=same fds=+0
        pkg  readContents(limit:4096)           directory       -> cocoa fileReadUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           fifo            -> cocoa fileReadUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           link-last       -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           missing         -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           missing-parent  -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           over-limit      -> cocoa fileReadTooLarge | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           parent-is-file  -> cocoa fileReadUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           socket          -> cocoa fileReadUnknown errno ENXIO | sentinel=same entry=same fds=+0
        pkg  readWindow(at:0,atMost:5)          regular         -> bytes(5) "regul" | sentinel=same entry=same fds=+0
        pkg  readWindow(at:100,atMost:4)        regular         -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  readWindow(at:17,atMost:4)         regular         -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  readWindow(at:3,atMost:0)          regular         -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  readWindow(at:5,atMost:100)        regular         -> bytes(12) "ar-contents\n" | sentinel=same entry=same fds=+0
        pkg  removeFileOrLinkEntry              at-limit        -> returned | sentinel=same entry=none fds=+0
        pkg  removeFileOrLinkEntry              dangling        -> returned | sentinel=same entry=none target=absent fds=+0
        pkg  removeFileOrLinkEntry              directory       -> returned | sentinel=same entry=same fds=+0
        pkg  removeFileOrLinkEntry              empty           -> returned | sentinel=same entry=none fds=+0
        pkg  removeFileOrLinkEntry              fifo            -> returned | sentinel=same entry=same fds=+0
        pkg  removeFileOrLinkEntry              link-last       -> returned | sentinel=same entry=none fds=+0
        pkg  removeFileOrLinkEntry              link-parent     -> returned | sentinel=same entry=none fds=+0
        pkg  removeFileOrLinkEntry              missing         -> returned | sentinel=same entry=same fds=+0
        pkg  removeFileOrLinkEntry              missing-parent  -> returned | sentinel=same entry=same fds=+0
        pkg  removeFileOrLinkEntry              over-limit      -> returned | sentinel=same entry=none fds=+0
        pkg  removeFileOrLinkEntry              parent-is-file  -> returned | sentinel=same entry=same fds=+0
        pkg  removeFileOrLinkEntry              regular         -> returned | sentinel=same entry=none fds=+0
        pkg  removeFileOrLinkEntry              socket          -> returned | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      at-limit        -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      dangling        -> syncfail open directory errno ENOTDIR | sentinel=same entry=same target=absent fds=+0
        pkg  syncDirectory                      device          -> syncfail open directory errno ENOTDIR | sentinel=same fds=+0
        pkg  syncDirectory                      directory       -> ok | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      empty           -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      fifo            -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      link-last       -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      link-parent     -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      missing         -> syncfail open directory errno ENOENT | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      missing-parent  -> syncfail open directory errno ENOENT | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      over-limit      -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      parent-is-file  -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      regular         -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      socket          -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory(folder)              missing         -> ok | sentinel=same entry=same fds=+0
        """#

    static let darwin = #"""
        app  createExclusive(mode:600)          at-limit        -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          dangling        -> errno EEXIST | sentinel=same entry=same target=absent fds=+0
        app  createExclusive(mode:600)          device          -> errno EEXIST | sentinel=same fds=+0
        app  createExclusive(mode:600)          directory       -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          empty           -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          fifo            -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          link-last       -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          link-parent     -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          missing         -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0) fds=+0
        app  createExclusive(mode:600)          missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          over-limit      -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          regular         -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          socket          -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:600)          unreadable      -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          at-limit        -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          dangling        -> errno EEXIST | sentinel=same entry=same target=absent fds=+0
        app  createExclusive(mode:666)          device          -> errno EEXIST | sentinel=same fds=+0
        app  createExclusive(mode:666)          directory       -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          empty           -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          fifo            -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          link-last       -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          link-parent     -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          missing         -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0) fds=+0
        app  createExclusive(mode:666)          missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          over-limit      -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          regular         -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          socket          -> errno EEXIST | sentinel=same entry=same fds=+0
        app  createExclusive(mode:666)          unreadable      -> errno EEXIST | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor: -1)         missing         -> nil | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            at-limit        -> identity == stat(name) | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  identity(ofDescriptor:)            device          -> errno EINVAL | sentinel=same fds=+0
        app  identity(ofDescriptor:)            directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            empty           -> identity == stat(name) | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            link-parent     -> identity == stat(name) | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            over-limit      -> identity == stat(name) | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            regular         -> identity == stat(name) | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            socket          -> errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        app  identity(ofDescriptor:)            unreadable      -> errno EACCES | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 at-limit        -> size=4096 identity==stat(name) | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  inspectRegularFile                 device          -> errno EINVAL | sentinel=same fds=+0
        app  inspectRegularFile                 directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 empty           -> size=0 identity==stat(name) | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 link-parent     -> size=12 identity==stat(name) | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 over-limit      -> size=4097 identity==stat(name) | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 regular         -> size=17 identity==stat(name) | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 socket          -> errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        app  inspectRegularFile                 unreadable      -> errno EACCES | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  mapRegularFile(limit:)             device          -> errno EINVAL | sentinel=same fds=+0
        app  mapRegularFile(limit:)             directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             over-limit      -> errno EFBIG | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             socket          -> errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:)             unreadable      -> errno EACCES | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:-1)           empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:-1)           regular         -> errno EFBIG | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  mapRegularFile(limit:strategy:auto device          -> errno EINVAL | sentinel=same fds=+0
        app  mapRegularFile(limit:strategy:auto directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto over-limit      -> errno EFBIG | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto socket          -> errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:auto unreadable      -> errno EACCES | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  mapRegularFile(limit:strategy:map) device          -> errno EINVAL | sentinel=same fds=+0
        app  mapRegularFile(limit:strategy:map) directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) over-limit      -> errno EFBIG | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) socket          -> errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:map) unreadable      -> errno EACCES | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  mapRegularFile(limit:strategy:read device          -> errno EINVAL | sentinel=same fds=+0
        app  mapRegularFile(limit:strategy:read directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read over-limit      -> errno EFBIG | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read socket          -> errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        app  mapRegularFile(limit:strategy:read unreadable      -> errno EACCES | sentinel=same entry=same fds=+0
        app  openExisting(append)               at-limit        -> fd reg w+append cloexec | sentinel=same entry=same fds=+0
        app  openExisting(append)               dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  openExisting(append)               device          -> errno EINVAL | sentinel=same fds=+0
        app  openExisting(append)               directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  openExisting(append)               empty           -> fd reg w+append cloexec | sentinel=same entry=same fds=+0
        app  openExisting(append)               fifo            -> errno ENXIO | sentinel=same entry=same fds=+0
        app  openExisting(append)               link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  openExisting(append)               link-parent     -> fd reg w+append cloexec | sentinel=same entry=same fds=+0
        app  openExisting(append)               missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  openExisting(append)               missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  openExisting(append)               over-limit      -> fd reg w+append cloexec | sentinel=same entry=same fds=+0
        app  openExisting(append)               parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  openExisting(append)               regular         -> fd reg w+append cloexec | sentinel=same entry=same fds=+0
        app  openExisting(append)               socket          -> errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        app  openExisting(append)               unreadable      -> errno EACCES | sentinel=same entry=same fds=+0
        app  openExisting(read)                 at-limit        -> fd reg r cloexec | sentinel=same entry=same fds=+0
        app  openExisting(read)                 dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  openExisting(read)                 device          -> errno EINVAL | sentinel=same fds=+0
        app  openExisting(read)                 directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  openExisting(read)                 empty           -> fd reg r cloexec | sentinel=same entry=same fds=+0
        app  openExisting(read)                 fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  openExisting(read)                 link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  openExisting(read)                 link-parent     -> fd reg r cloexec | sentinel=same entry=same fds=+0
        app  openExisting(read)                 missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  openExisting(read)                 missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  openExisting(read)                 over-limit      -> fd reg r cloexec | sentinel=same entry=same fds=+0
        app  openExisting(read)                 parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  openExisting(read)                 regular         -> fd reg r cloexec | sentinel=same entry=same fds=+0
        app  openExisting(read)                 socket          -> errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        app  openExisting(read)                 unreadable      -> errno EACCES | sentinel=same entry=same fds=+0
        app  openExisting(read)+swap            regular         -> identity!=name read=bytes(17) "regular-contents\n" | sentinel=same entry=reg(12) fds=+0
        app  openExisting(write)                at-limit        -> fd reg w cloexec | sentinel=same entry=same fds=+0
        app  openExisting(write)                dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  openExisting(write)                device          -> errno EINVAL | sentinel=same fds=+0
        app  openExisting(write)                directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  openExisting(write)                empty           -> fd reg w cloexec | sentinel=same entry=same fds=+0
        app  openExisting(write)                fifo            -> errno ENXIO | sentinel=same entry=same fds=+0
        app  openExisting(write)                link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  openExisting(write)                link-parent     -> fd reg w cloexec | sentinel=same entry=same fds=+0
        app  openExisting(write)                missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  openExisting(write)                missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  openExisting(write)                over-limit      -> fd reg w cloexec | sentinel=same entry=same fds=+0
        app  openExisting(write)                parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  openExisting(write)                regular         -> fd reg w cloexec | sentinel=same entry=same fds=+0
        app  openExisting(write)                socket          -> errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        app  openExisting(write)                unreadable      -> errno EACCES | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:-1)          empty           -> errno EFBIG | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:-1)          regular         -> errno EFBIG | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:0)           empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:0)           regular         -> errno EFBIG | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        dangling        -> errno ELOOP | sentinel=same entry=same target=absent fds=+0
        app  readRegularFile(limit:4096)        device          -> errno EINVAL | sentinel=same fds=+0
        app  readRegularFile(limit:4096)        directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        fifo            -> errno EINVAL | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        link-last       -> errno ELOOP | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        missing         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        over-limit      -> errno EFBIG | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        socket          -> errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        app  readRegularFile(limit:4096)        unreadable      -> errno EACCES | sentinel=same entry=same fds=+0
        app  removeEntry                        at-limit        -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        dangling        -> ok | sentinel=same entry=none target=absent fds=+0
        app  removeEntry                        directory       -> errno EPERM | sentinel=same entry=same fds=+0
        app  removeEntry                        empty           -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        fifo            -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        link-last       -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        link-parent     -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        missing         -> ok | sentinel=same entry=same fds=+0
        app  removeEntry                        missing-parent  -> ok | sentinel=same entry=same fds=+0
        app  removeEntry                        over-limit      -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  removeEntry                        regular         -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        socket          -> ok | sentinel=same entry=none fds=+0
        app  removeEntry                        unreadable      -> ok | sentinel=same entry=none fds=+0
        app  replaceEntry(from: missing)        regular         -> errno ENOENT | sentinel=same entry=same fds=+0
        app  replaceEntry(from:to:)             at-limit        -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             dangling        -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) target=absent fds=+0
        app  replaceEntry(from:to:)             directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  replaceEntry(from:to:)             empty           -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             fifo            -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             link-last       -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             link-parent     -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             missing         -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  replaceEntry(from:to:)             over-limit      -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  replaceEntry(from:to:)             regular         -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             socket          -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  replaceEntry(from:to:)             unreadable      -> ok source=none bytes(7) "source\n" | sentinel=same entry=reg(7) fds=+0
        app  temporaryPath(besides:)            missing         -> sameFolder=true shape=true distinct=true | sentinel=same entry=same fds=+0
        app  writeNewFile(mode:600)             missing         -> ok mode=asRef | sentinel=same entry=reg(2) fds=+0
        app  writeNewFile(mode:600)             regular         -> ok mode=asRef | sentinel=same entry=reg(2) fds=+0
        app  writeNewFile(mode:666)             at-limit        -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             dangling        -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) target=absent fds=+0
        app  writeNewFile(mode:666)             directory       -> errno EISDIR | sentinel=same entry=same fds=+0
        app  writeNewFile(mode:666)             empty           -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             fifo            -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             link-last       -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             link-parent     -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             missing         -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             missing-parent  -> errno ENOENT | sentinel=same entry=same fds=+0
        app  writeNewFile(mode:666)             over-limit      -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             parent-is-file  -> errno ENOTDIR | sentinel=same entry=same fds=+0
        app  writeNewFile(mode:666)             regular         -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             socket          -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        app  writeNewFile(mode:666)             unreadable      -> ok identity==stat(name) bytes(13) "new-contents\n" mode=asRef | sentinel=same entry=reg(13) fds=+0
        pkg  createExclusive(mode:600)          at-limit        -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          dangling        -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same target=absent fds=+0
        pkg  createExclusive(mode:600)          device          -> cocoa fileWriteUnknown errno EEXIST | sentinel=same fds=+0
        pkg  createExclusive(mode:600)          directory       -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          empty           -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          fifo            -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          link-last       -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          link-parent     -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          missing         -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0) fds=+0
        pkg  createExclusive(mode:600)          missing-parent  -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          over-limit      -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          parent-is-file  -> cocoa fileWriteUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          regular         -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          socket          -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:600)          unreadable      -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up at-limit        -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up dangling        -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same target=absent fds=+0
        pkg  createExclusive(mode:666,access:up device          -> cocoa fileWriteUnknown errno EEXIST | sentinel=same fds=+0
        pkg  createExclusive(mode:666,access:up directory       -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up empty           -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up fifo            -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up link-last       -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up link-parent     -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up missing         -> fd reg rw cloexec mode=asRef | sentinel=same entry=reg(0) fds=+0
        pkg  createExclusive(mode:666,access:up missing-parent  -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up over-limit      -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up parent-is-file  -> cocoa fileWriteUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up regular         -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up socket          -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createExclusive(mode:666,access:up unreadable      -> cocoa fileWriteUnknown errno EEXIST | sentinel=same entry=same fds=+0
        pkg  createTruncated                    at-limit        -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0):sameino fds=+0
        pkg  createTruncated                    dangling        -> cocoa fileWriteUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  createTruncated                    directory       -> cocoa fileWriteUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  createTruncated                    empty           -> fd reg w cloexec mode=asRef | sentinel=same entry=same fds=+0
        pkg  createTruncated                    fifo            -> cocoa fileWriteUnknown errno ENXIO | sentinel=same entry=same fds=+0
        pkg  createTruncated                    link-last       -> cocoa fileWriteUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  createTruncated                    link-parent     -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0):sameino fds=+0
        pkg  createTruncated                    missing         -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0) fds=+0
        pkg  createTruncated                    missing-parent  -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  createTruncated                    over-limit      -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0):sameino fds=+0
        pkg  createTruncated                    parent-is-file  -> cocoa fileWriteUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  createTruncated                    regular         -> fd reg w cloexec mode=asRef | sentinel=same entry=reg(0):sameino fds=+0
        pkg  createTruncated                    socket          -> cocoa fileWriteUnknown errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        pkg  createTruncated                    unreadable      -> cocoa fileWriteNoPermission errno EACCES | sentinel=same entry=same fds=+0
        pkg  mappedContents                     at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        pkg  mappedContents                     dangling        -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  mappedContents                     device          -> cocoa fileReadUnknown errno EINVAL | sentinel=same fds=+0
        pkg  mappedContents                     directory       -> cocoa fileReadUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents                     empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  mappedContents                     fifo            -> cocoa fileReadUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  mappedContents                     link-last       -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  mappedContents                     link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents                     missing         -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents                     missing-parent  -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents                     over-limit      -> bytes(4097) fnv=f90668f76ee977df | sentinel=same entry=same fds=+0
        pkg  mappedContents                     parent-is-file  -> cocoa fileReadUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents                     regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents                     socket          -> cocoa fileReadUnknown errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        pkg  mappedContents                     unreadable      -> cocoa fileReadNoPermission errno EACCES | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) dangling        -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  mappedContents(strategy:automatic) device          -> cocoa fileReadUnknown errno EINVAL | sentinel=same fds=+0
        pkg  mappedContents(strategy:automatic) directory       -> cocoa fileReadUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) fifo            -> cocoa fileReadUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) link-last       -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) missing         -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) missing-parent  -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) over-limit      -> bytes(4097) fnv=f90668f76ee977df | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) parent-is-file  -> cocoa fileReadUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) socket          -> cocoa fileReadUnknown errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:automatic) unreadable      -> cocoa fileReadNoPermission errno EACCES | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       dangling        -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  mappedContents(strategy:map)       device          -> cocoa fileReadUnknown errno EINVAL | sentinel=same fds=+0
        pkg  mappedContents(strategy:map)       directory       -> cocoa fileReadUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       fifo            -> cocoa fileReadUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       link-last       -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       missing         -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       missing-parent  -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       over-limit      -> bytes(4097) fnv=f90668f76ee977df | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       parent-is-file  -> cocoa fileReadUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       socket          -> cocoa fileReadUnknown errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:map)       unreadable      -> cocoa fileReadNoPermission errno EACCES | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      dangling        -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  mappedContents(strategy:read)      device          -> cocoa fileReadUnknown errno EINVAL | sentinel=same fds=+0
        pkg  mappedContents(strategy:read)      directory       -> cocoa fileReadUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      fifo            -> cocoa fileReadUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      link-last       -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      missing         -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      missing-parent  -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      over-limit      -> bytes(4097) fnv=f90668f76ee977df | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      parent-is-file  -> cocoa fileReadUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      socket          -> cocoa fileReadUnknown errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        pkg  mappedContents(strategy:read)      unreadable      -> cocoa fileReadNoPermission errno EACCES | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 at-limit        -> fd reg r cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 dangling        -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  openExisting(read)                 device          -> cocoa fileReadUnknown errno EINVAL | sentinel=same fds=+0
        pkg  openExisting(read)                 directory       -> cocoa fileReadUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 empty           -> fd reg r cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 fifo            -> cocoa fileReadUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 link-last       -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 link-parent     -> fd reg r cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 missing         -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 missing-parent  -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 over-limit      -> fd reg r cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 parent-is-file  -> cocoa fileReadUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 regular         -> fd reg r cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 socket          -> cocoa fileReadUnknown errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        pkg  openExisting(read)                 unreadable      -> cocoa fileReadNoPermission errno EACCES | sentinel=same entry=same fds=+0
        pkg  openExisting(read)+swap            regular         -> read=bytes(17) "regular-contents\n" | sentinel=same entry=reg(12) fds=+0
        pkg  openExisting(update)               at-limit        -> fd reg rw cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               dangling        -> cocoa fileWriteUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  openExisting(update)               device          -> cocoa fileWriteUnknown errno EINVAL | sentinel=same fds=+0
        pkg  openExisting(update)               directory       -> cocoa fileWriteUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               empty           -> fd reg rw cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               fifo            -> cocoa fileWriteUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               link-last       -> cocoa fileWriteUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               link-parent     -> fd reg rw cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               missing         -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               missing-parent  -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               over-limit      -> fd reg rw cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               parent-is-file  -> cocoa fileWriteUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               regular         -> fd reg rw cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               socket          -> cocoa fileWriteUnknown errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        pkg  openExisting(update)               unreadable      -> cocoa fileWriteNoPermission errno EACCES | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                at-limit        -> fd reg w cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                dangling        -> cocoa fileWriteUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  openExisting(write)                device          -> cocoa fileWriteUnknown errno EINVAL | sentinel=same fds=+0
        pkg  openExisting(write)                directory       -> cocoa fileWriteUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                empty           -> fd reg w cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                fifo            -> cocoa fileWriteUnknown errno ENXIO | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                link-last       -> cocoa fileWriteUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                link-parent     -> fd reg w cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                missing         -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                missing-parent  -> cocoa fileNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                over-limit      -> fd reg w cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                parent-is-file  -> cocoa fileWriteUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                regular         -> fd reg w cloexec | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                socket          -> cocoa fileWriteUnknown errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        pkg  openExisting(write)                unreadable      -> cocoa fileWriteNoPermission errno EACCES | sentinel=same entry=same fds=+0
        pkg  readContents(limit:-1)             empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  readContents(limit:-1)             regular         -> cocoa fileReadTooLarge | sentinel=same entry=same fds=+0
        pkg  readContents(limit:0)              empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  readContents(limit:0)              regular         -> cocoa fileReadTooLarge | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           at-limit        -> bytes(4096) fnv=b067bcd54bc3aac5 | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           dangling        -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same target=absent fds=+0
        pkg  readContents(limit:4096)           device          -> cocoa fileReadUnknown errno EINVAL | sentinel=same fds=+0
        pkg  readContents(limit:4096)           directory       -> cocoa fileReadUnknown errno EISDIR | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           empty           -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           fifo            -> cocoa fileReadUnknown errno EINVAL | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           link-last       -> cocoa fileReadUnknown errno ELOOP | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           link-parent     -> bytes(12) "behind-link\n" | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           missing         -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           missing-parent  -> cocoa fileReadNoSuchFile errno ENOENT | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           over-limit      -> cocoa fileReadTooLarge | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           parent-is-file  -> cocoa fileReadUnknown errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           regular         -> bytes(17) "regular-contents\n" | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           socket          -> cocoa fileReadUnknown errno EOPNOTSUPP | sentinel=same entry=same fds=+0
        pkg  readContents(limit:4096)           unreadable      -> cocoa fileReadNoPermission errno EACCES | sentinel=same entry=same fds=+0
        pkg  readWindow(at:0,atMost:5)          regular         -> bytes(5) "regul" | sentinel=same entry=same fds=+0
        pkg  readWindow(at:100,atMost:4)        regular         -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  readWindow(at:17,atMost:4)         regular         -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  readWindow(at:3,atMost:0)          regular         -> bytes(0) "" | sentinel=same entry=same fds=+0
        pkg  readWindow(at:5,atMost:100)        regular         -> bytes(12) "ar-contents\n" | sentinel=same entry=same fds=+0
        pkg  removeFileOrLinkEntry              at-limit        -> returned | sentinel=same entry=none fds=+0
        pkg  removeFileOrLinkEntry              dangling        -> returned | sentinel=same entry=none target=absent fds=+0
        pkg  removeFileOrLinkEntry              directory       -> returned | sentinel=same entry=same fds=+0
        pkg  removeFileOrLinkEntry              empty           -> returned | sentinel=same entry=none fds=+0
        pkg  removeFileOrLinkEntry              fifo            -> returned | sentinel=same entry=same fds=+0
        pkg  removeFileOrLinkEntry              link-last       -> returned | sentinel=same entry=none fds=+0
        pkg  removeFileOrLinkEntry              link-parent     -> returned | sentinel=same entry=none fds=+0
        pkg  removeFileOrLinkEntry              missing         -> returned | sentinel=same entry=same fds=+0
        pkg  removeFileOrLinkEntry              missing-parent  -> returned | sentinel=same entry=same fds=+0
        pkg  removeFileOrLinkEntry              over-limit      -> returned | sentinel=same entry=none fds=+0
        pkg  removeFileOrLinkEntry              parent-is-file  -> returned | sentinel=same entry=same fds=+0
        pkg  removeFileOrLinkEntry              regular         -> returned | sentinel=same entry=none fds=+0
        pkg  removeFileOrLinkEntry              socket          -> returned | sentinel=same entry=same fds=+0
        pkg  removeFileOrLinkEntry              unreadable      -> returned | sentinel=same entry=none fds=+0
        pkg  syncDirectory                      at-limit        -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      dangling        -> syncfail open directory errno ENOTDIR | sentinel=same entry=same target=absent fds=+0
        pkg  syncDirectory                      device          -> syncfail open directory errno ENOTDIR | sentinel=same fds=+0
        pkg  syncDirectory                      directory       -> ok | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      empty           -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      fifo            -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      link-last       -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      link-parent     -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      missing         -> syncfail open directory errno ENOENT | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      missing-parent  -> syncfail open directory errno ENOENT | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      over-limit      -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      parent-is-file  -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      regular         -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      socket          -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory                      unreadable      -> syncfail open directory errno ENOTDIR | sentinel=same entry=same fds=+0
        pkg  syncDirectory(folder)              missing         -> ok | sentinel=same entry=same fds=+0
        """#
}
