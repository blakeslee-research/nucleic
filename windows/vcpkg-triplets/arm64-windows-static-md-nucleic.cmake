# ARM64 twin of `x64-windows-static-md-nucleic.cmake` — see that file for why the define is here.
set(VCPKG_TARGET_ARCHITECTURE arm64)
set(VCPKG_CRT_LINKAGE dynamic)
set(VCPKG_LIBRARY_LINKAGE static)
set(VCPKG_C_FLAGS "/DSQLITE_ENABLE_SNAPSHOT")
set(VCPKG_CXX_FLAGS "/DSQLITE_ENABLE_SNAPSHOT")
