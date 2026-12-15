#pragma once

// Narrow compatibility surface for the existing read-only Rail mapping.
// Header search includes this directory only in the Windows kernel target.
#include <windows.h>
#include <io.h>
#include <stddef.h>

#define PROT_READ 1
#define MAP_PRIVATE 2
#define MAP_FAILED ((void*)-1)

inline void* mmap(void* address, size_t length, int protection, int flags,
                  int fd, long long offset) noexcept {
    if (address || !length || protection!=PROT_READ || flags!=MAP_PRIVATE || offset!=0)
        return MAP_FAILED;
    const auto file=reinterpret_cast<HANDLE>(_get_osfhandle(fd));
    if (file==INVALID_HANDLE_VALUE) return MAP_FAILED;
    const auto mapping=CreateFileMappingW(file,nullptr,PAGE_READONLY,0,0,nullptr);
    if (!mapping) return MAP_FAILED;
    void* bytes=MapViewOfFile(mapping,FILE_MAP_READ,0,0,length);
    CloseHandle(mapping);
    return bytes ? bytes : MAP_FAILED;
}

inline int munmap(void* bytes, size_t) noexcept {
    return UnmapViewOfFile(bytes) ? 0 : -1;
}
